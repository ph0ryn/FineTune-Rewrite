#include "AudioDSP/Dynamics.hpp"
#include "CallbackSlots.hpp"
#include "CallbackTiming.hpp"
#include "CoherentLevels.hpp"
#include "HalAPI.hpp"
#include "PreparedState.hpp"
#include <algorithm>
#include <bit>
#include <cmath>
#include <cstring>
#include <mach/message.h>
#include <mutex>
#include <new>
#include <unistd.h>

#if defined(__aarch64__)
#include <arm_neon.h>
#endif

namespace finetune::runtime {
static_assert(std::atomic<bool>::is_always_lock_free);
struct RenderState {
    // Control plane: installed or read by the serialized NRT owner and only read by callbacks
    // (aside from explicit invalidation). Keeping it on separate cache lines stops NRT reads
    // and rare writes from contesting the lines the callback dirties every period.
    struct alignas(128) Control {
        explicit Control(FTNativeLevels initial) noexcept : levels(initial) {}
        CoherentLevels levels;
        StateMailbox commands;
        std::unique_ptr<FTPipeline, decltype(&ft_pipeline_destroy)> pipeline{nullptr,
                                                                             ft_pipeline_destroy};
        FormatCertificate format;
        std::unique_ptr<float[]> input, output;
        AudioObjectID aggregate = kAudioObjectUnknown;
        float coefficient = 1;
        std::atomic<bool> ready{false}, permit{false}, invalidated{false};
        std::atomic<std::uint64_t> minimumRevision{0};
        std::atomic<bool> invalidationClaimed{false}, invalidationReady{false};
        // Written once by the claimant, then immutable.
        FTNativeInvalidationSnapshot invalidation{};
    };
    // Hot callback record: every field here is written or reread per period.
    struct alignas(128) Realtime {
        explicit Realtime(FTNativeLevels initial) noexcept
            : cachedFastLevels(initial), cachedFullLevels(initial), cachedLevels(initial) {}
        CallbackTiming timing;
        FTNativeLevels cachedFastLevels, cachedFullLevels, cachedLevels;
        std::uint64_t installedRevision = 0; // Exclusive callback consumer after ready.
        // RT-local shadows: monotonic latches and unchanged revisions skip redundant stores.
        std::uint64_t processingShadow = 0, levelsShadow = 0, appliedShadow = 0,
                      callbacksShadow = 0;
        bool armedShadow = false, firstAppliedShadow = false;
        std::atomic_flag executing = ATOMIC_FLAG_INIT;
        std::atomic<bool> armed{false}, firstApplied{false};
        std::atomic<std::uint64_t> processingRevision{0}, levelsRevision{0}, appliedRevision{0};
        std::atomic<std::uint64_t> callbacks{0}, callbackErrors{0}, errorWord{0};
        std::atomic<std::uint32_t> peak{0};
    };
    explicit RenderState(FTNativeLevels initial) noexcept : control(initial), realtime(initial) {}
    Control control;
    Realtime realtime;
};
struct Listener {
    AudioObjectID object;
    AudioObjectPropertyAddress property;
};
namespace {
// Trivial stable callback metadata is never destroyed/reallocated per route.
constinit CallbackSlots callbackSlots;
std::mutex registryWriter;
std::mutex ownersWriter;
constinit std::array<FTNativeRoute *, CallbackSlots::capacity> owners{};
constexpr std::int32_t invalidInput = -5100, invalidFormat = -5101, concurrentCallback = -5102;

std::uint64_t packError(FTNativeError error) noexcept {
    return std::uint64_t{static_cast<std::uint32_t>(error.code)} |
           (std::uint64_t{static_cast<std::uint32_t>(error.operation)} << 32) |
           (std::uint64_t{static_cast<std::uint32_t>(error.kind)} << 48);
}
FTNativeError unpackError(std::uint64_t value) noexcept {
    return {static_cast<FTNativeFailureKind>((value >> 48) & 0xFF),
            static_cast<FTNativeOperation>((value >> 32) & 0xFFFF),
            std::bit_cast<std::int32_t>(static_cast<std::uint32_t>(value))};
}
void clearOutput(AudioBufferList *output) noexcept {
    if (!output)
        return;
    for (UInt32 b = 0; b < output->mNumberBuffers; ++b)
        if (output->mBuffers[b].mData)
            std::memset(output->mBuffers[b].mData, 0, output->mBuffers[b].mDataByteSize);
}
void recordError(RenderState &state, FTNativeError error) noexcept {
    state.realtime.errorWord.store(packError(error), std::memory_order_release);
    state.realtime.callbackErrors.fetch_add(1, std::memory_order_relaxed);
    state.realtime.peak.store(0, std::memory_order_relaxed);
}
FTNativeInvalidationSnapshot invalidationSnapshot(const RenderState &state) noexcept {
    if (!state.control.invalidationReady.load(std::memory_order_acquire))
        return {};
    return state.control.invalidation;
}
void invalidate(RenderState &state, CallbackCookie cookie, FTNativeOperation operation,
                const FTNativeInvalidationSnapshot &metadata) noexcept {
    // Close render admission before diagnostics. The existing callback lease protects the
    // record through publication; reclamation still waits for this reader to leave.
    state.control.permit.store(false, std::memory_order_release);
    recordError(state, failure(FT_NATIVE_BINDING_CHANGED, operation, invalidFormat));
    state.control.invalidated.store(true, std::memory_order_release);
    callbackSlots.close(cookie);
    bool expected = false;
    // One bounded attempt only. First claimant is diagnostic evidence, not causal ordering.
    if (state.control.invalidationClaimed.compare_exchange_strong(expected, true,
                                                                  std::memory_order_relaxed)) {
        state.control.invalidation = metadata;
        state.control.invalidationReady.store(true, std::memory_order_release);
    }
}
// 0=valid, 1=normal disabled/absent data, 2=metadata violates the immutable certificate.
int frames(const AudioBufferList *buffers, const StereoLayout &layout, std::uint32_t maximum,
           std::uint32_t &count) noexcept {
    if (!buffers || buffers->mNumberBuffers != layout.bufferCount ||
        (layout.bufferCount != 1 && layout.bufferCount != 2))
        return 2;
    count = 0;
    bool missing = false;
    // A certified layout is either one interleaved stereo buffer (two floats) or two mono
    // buffers (one float each), so the element size is a fixed shift instead of a divide.
    const UInt32 shift = layout.bufferCount == 1 ? 3 : 2;
    const UInt32 mask = (UInt32{1} << shift) - 1;
    for (UInt32 b = 0; b < layout.bufferCount; ++b) {
        const auto &buffer = buffers->mBuffers[b];
        if (buffer.mNumberChannels != layout.channels[b] || (buffer.mDataByteSize & mask) != 0)
            return 2;
        const auto current = static_cast<std::uint32_t>(buffer.mDataByteSize >> shift);
        if (current > maximum || (b != 0 && current != count))
            return 2;
        count = current;
        if (!buffer.mData)
            missing = true;
        else if (reinterpret_cast<std::uintptr_t>(buffer.mData) % alignof(float) != 0)
            return 2;
    }
    return missing ? 1 : 0;
}
bool overlapsRange(const void *first, const void *second, std::size_t bytes) noexcept {
    const auto a = reinterpret_cast<std::uintptr_t>(first);
    const auto b = reinterpret_cast<std::uintptr_t>(second);
    return a < b + bytes && b < a + bytes;
}
void clearPeak(RenderState &state) noexcept {
    if (state.realtime.peak.load(std::memory_order_relaxed) != 0)
        state.realtime.peak.store(0, std::memory_order_relaxed);
}
// Copies the rendered block to the HAL buffer and measures its peak in one pass instead of a
// peak scan followed by a second bound copy. Two accumulators break the serial max chain.
float copyAndPeak(float *destination, const float *source, std::uint32_t count) noexcept {
    float peak = 0;
#if defined(__aarch64__)
    float32x4_t maximum0 = vdupq_n_f32(0), maximum1 = vdupq_n_f32(0);
    std::uint32_t index = 0;
    for (; index + 8 <= count; index += 8) {
        const float32x4_t first = vld1q_f32(source + index);
        const float32x4_t second = vld1q_f32(source + index + 4);
        vst1q_f32(destination + index, first);
        vst1q_f32(destination + index + 4, second);
        maximum0 = vmaxq_f32(maximum0, vabsq_f32(first));
        maximum1 = vmaxq_f32(maximum1, vabsq_f32(second));
    }
    peak = vmaxvq_f32(vmaxq_f32(maximum0, maximum1));
#else
    std::uint32_t index = 0;
#endif
    for (; index < count; ++index) {
        const float value = source[index];
        destination[index] = value;
        peak = std::max(peak, std::fabs(value));
    }
    return peak;
}
// Splits an interleaved stereo block into two mono destinations and measures its peak in one
// pass. vld2q_f32 is the deinterleaving load that feeds both planar stores.
float splitAndPeak(float *left, float *right, const float *source, std::uint32_t frames) noexcept {
    float peak = 0;
#if defined(__aarch64__)
    float32x4_t maximum = vdupq_n_f32(0);
    std::uint32_t frame = 0;
    for (; frame + 4 <= frames; frame += 4) {
        const float32x4x2_t pair = vld2q_f32(source + frame * 2);
        vst1q_f32(left + frame, pair.val[0]);
        vst1q_f32(right + frame, pair.val[1]);
        maximum = vmaxq_f32(maximum, vmaxq_f32(vabsq_f32(pair.val[0]), vabsq_f32(pair.val[1])));
    }
    peak = vmaxvq_f32(maximum);
#else
    std::uint32_t frame = 0;
#endif
    for (; frame < frames; ++frame) {
        const float first = source[frame * 2];
        const float second = source[frame * 2 + 1];
        left[frame] = first;
        right[frame] = second;
        peak = std::max(peak, std::max(std::fabs(first), std::fabs(second)));
    }
    return peak;
}
OSStatus audioCallback(AudioObjectID device, const AudioTimeStamp *now,
                       const AudioBufferList *input, const AudioTimeStamp *inputTime,
                       AudioBufferList *output, const AudioTimeStamp *outputTime,
                       void *data) noexcept CA_REALTIME_API {
    const auto cookie = CallbackCookie::fromOpaque(data);
    auto lease = callbackSlots.enter(cookie);
    if (!lease) {
        clearOutput(output);
        return noErr;
    }
    auto &state = *static_cast<RenderState *>(lease.context());
    if (!state.control.ready.load(std::memory_order_acquire) ||
        state.control.invalidated.load(std::memory_order_acquire)) {
        clearOutput(output);
        return noErr;
    }
    if (state.realtime.executing.test_and_set(std::memory_order_acquire)) {
        recordError(state, failure(FT_NATIVE_FAILURE, FT_NATIVE_PROCESS, concurrentCallback));
        clearOutput(output);
        return noErr;
    }
    struct Execution {
        std::atomic_flag &flag;
        ~Execution() { flag.clear(std::memory_order_release); }
    } execution{state.realtime.executing};
    // The callback executes under the exclusive `executing` guard, so the counter needs no
    // read-modify-write: an RT-local shadow plus one relaxed store keeps the same value visible.
    state.realtime.callbacks.store(++state.realtime.callbacksShadow, std::memory_order_relaxed);
    std::uint32_t inputFrames = 0, outputFrames = 0;
    const auto inputStatus =
        frames(input, state.control.format.input, state.control.format.maximumFrames, inputFrames);
    const auto outputStatus = frames(output, state.control.format.output,
                                     state.control.format.maximumFrames, outputFrames);
    if (device != state.control.aggregate || inputStatus == 2 || outputStatus != 0 ||
        inputFrames != outputFrames) {
        // Reuse the original validation results and precedence; do not inspect buffers again.
        FTNativeInvalidationSnapshot metadata{};
        metadata.source = FT_NATIVE_INVALIDATION_IO;
        metadata.reason = device != state.control.aggregate ? FT_NATIVE_INVALIDATION_IO_WRONG_DEVICE
                          : inputStatus == 2                ? FT_NATIVE_INVALIDATION_IO_INPUT_SHAPE
                          : outputStatus == 2               ? FT_NATIVE_INVALIDATION_IO_OUTPUT_SHAPE
                          : outputStatus == 1 ? FT_NATIVE_INVALIDATION_IO_ABSENT_OUTPUT
                                              : FT_NATIVE_INVALIDATION_IO_FRAME_MISMATCH;
        metadata.observed_device_id = device;
        metadata.expected_device_id = state.control.aggregate;
        invalidate(state, cookie, FT_NATIVE_CERTIFY_FORMAT, metadata);
        clearOutput(output);
        return noErr;
    }
    const auto timing =
        state.realtime.timing.observe(now, inputTime, outputTime, inputFrames, outputFrames,
                                      inputStatus == 1 || inputFrames == 0);
    const auto arm = [&state]() noexcept {
        // Monotonic latch: one release store, never one per callback.
        if (!state.realtime.armedShadow) {
            state.realtime.armedShadow = true;
            state.realtime.armed.store(true, std::memory_order_release);
        }
    };
    // Diagnostics must describe samples actually handed to the HAL: silent paths get a zeroed
    // scratch buffer so a transition into silence is recorded instead of a muted DSP waveform.
    // With timing disabled nothing observes that scratch buffer, so the fill and scan are skipped.
    auto observeSilence = [&]() noexcept {
        if (!state.realtime.timing.isEnabled())
            return;
        state.realtime.timing.resetFidelityBaseline();
        if (outputFrames)
            std::fill_n(state.control.output.get(), outputFrames * 2, 0.0F);
        state.realtime.timing.observeOutput(state.control.output.get(), outputFrames * 2);
    };
    // An idle tap may advertise valid frames without source data. A certified nonzero output
    // callback establishes transport readiness, not capture authorization or first-applied audio.
    // Do not keep the old physical IO alive waiting for an idle app to produce samples.
    if (inputStatus == 1 || inputFrames == 0) {
        if (outputFrames != 0)
            arm();
        observeSilence();
        clearOutput(output);
        clearPeak(state);
        return noErr;
    }
    const float *pipelineInput = nullptr;
    if (state.control.format.input.bufferCount == 1) {
        // Interleaved stereo: process the HAL tap buffer directly. state.control.output is a
        // private heap buffer allocated during prepare, so external HAL buffers cannot legitimately
        // overlap it; reject any theoretical overlap without allocating an unused scratch buffer.
        const auto *direct = static_cast<const float *>(input->mBuffers[0].mData);
        const auto bytes = static_cast<std::size_t>(inputFrames) * 2 * sizeof(float);
        if (overlapsRange(direct, state.control.output.get(), bytes)) {
            if (!state.control.input) {
                recordError(state, failure(FT_NATIVE_FAILURE, FT_NATIVE_PROCESS, invalidInput));
                observeSilence();
                clearOutput(output);
                return noErr;
            }
            std::memcpy(state.control.input.get(), direct, bytes);
            pipelineInput = state.control.input.get();
        } else {
            pipelineInput = direct;
        }
    } else {
        const auto *left = static_cast<const float *>(input->mBuffers[0].mData);
        const auto *right = static_cast<const float *>(input->mBuffers[1].mData);
        auto *interleaved = state.control.input.get();
        for (std::uint32_t f = 0; f < inputFrames; ++f) {
            interleaved[f * 2] = left[f];
            interleaved[f * 2 + 1] = right[f];
        }
        pipelineInput = interleaved;
    }
    // Diagnose the samples that actually feed the pipeline, including the direct tap buffer.
    state.realtime.timing.observeInput(pipelineInput, inputFrames * 2);
    state.control.levels.tryRead(
        state.realtime.cachedFastLevels); // Exactly one bounded attempt; keep the last
                                          // coherent tuple on interference.
    state.control.commands.apply(state.control.pipeline.get(), state.realtime.installedRevision,
                                 state.realtime.cachedFullLevels);
    state.realtime.cachedLevels =
        state.realtime.cachedFastLevels.revision >= state.realtime.cachedFullLevels.revision
            ? state.realtime.cachedFastLevels
            : state.realtime.cachedFullLevels;
    const auto status = ft_pipeline_process(
        state.control.pipeline.get(), {pipelineInput, inputFrames, 2},
        {state.control.output.get(), outputFrames, 2},
        {state.realtime.cachedLevels.target_gain, 1, 1, state.control.coefficient, 0, 1});
    if (status != FT_PIPELINE_OK) {
        recordError(state, failure(FT_NATIVE_FAILURE, FT_NATIVE_PROCESS,
                                   static_cast<std::int32_t>(status)));
        observeSilence();
        clearOutput(output);
        return noErr;
    }
    // RT-local shadows: store a revision only when it actually changes.
    if (state.realtime.installedRevision != state.realtime.processingShadow) {
        state.realtime.processingShadow = state.realtime.installedRevision;
        state.realtime.processingRevision.store(state.realtime.installedRevision,
                                                std::memory_order_release);
    }
    if (state.realtime.cachedLevels.revision != state.realtime.levelsShadow) {
        state.realtime.levelsShadow = state.realtime.cachedLevels.revision;
        state.realtime.levelsRevision.store(state.realtime.cachedLevels.revision,
                                            std::memory_order_release);
    }
    arm();
    const bool permitRequested = state.control.permit.load(std::memory_order_acquire);
    const auto required = state.control.minimumRevision.load(std::memory_order_acquire);
    const bool permitted = permitRequested && state.realtime.installedRevision >= required &&
                           state.realtime.cachedLevels.revision >= required;
    if (!permitted || state.realtime.cachedLevels.muted) {
        observeSilence();
        clearOutput(output);
        clearPeak(state);
    } else {
        state.realtime.timing.observeOutput(state.control.output.get(), outputFrames * 2);
        state.realtime.timing.observeFidelity(pipelineInput, state.control.output.get(),
                                              outputFrames,
                                              state.realtime.cachedLevels.target_gain);
        float peak = 0;
        if (state.control.format.output.bufferCount == 1) {
            peak = copyAndPeak(static_cast<float *>(output->mBuffers[0].mData),
                               state.control.output.get(), outputFrames * 2);
        } else {
            auto *left = static_cast<float *>(output->mBuffers[0].mData);
            auto *right = static_cast<float *>(output->mBuffers[1].mData);
            peak = splitAndPeak(left, right, state.control.output.get(), outputFrames);
        }
        state.realtime.peak.store(std::bit_cast<std::uint32_t>(peak), std::memory_order_release);
    }
    if (permitted) {
        const auto applied =
            std::min(state.realtime.installedRevision, state.realtime.cachedLevels.revision);
        if (applied != state.realtime.appliedShadow) {
            state.realtime.appliedShadow = applied;
            state.realtime.appliedRevision.store(applied, std::memory_order_release);
        }
        if (!state.realtime.firstAppliedShadow) {
            state.realtime.firstAppliedShadow = true;
            state.realtime.firstApplied.store(true, std::memory_order_release);
        }
    }
    return noErr;
}
OSStatus propertyChanged(AudioObjectID object, UInt32 count,
                         const AudioObjectPropertyAddress *properties, void *data) noexcept {
    const auto cookie = CallbackCookie::fromOpaque(data);
    auto lease = callbackSlots.enter(cookie);
    if (!lease)
        return noErr;
    auto &state = *static_cast<RenderState *>(lease.context());
    FTNativeInvalidationSnapshot metadata{};
    metadata.source = FT_NATIVE_INVALIDATION_PROPERTY;
    metadata.reason = FT_NATIVE_INVALIDATION_PROPERTY_NOTIFICATION;
    metadata.property_object_id = object;
    metadata.property_count = count;
    if (count && properties) {
        metadata.has_property_address = true;
        metadata.property_selector = properties[0].mSelector;
        metadata.property_scope = properties[0].mScope;
        metadata.property_element = properties[0].mElement;
    }
    const auto operation =
        metadata.has_property_address && metadata.property_selector == kAudioProcessPropertyPID
            ? FT_NATIVE_RESOLVE_PROCESS
            : FT_NATIVE_CERTIFY_FORMAT;
    invalidate(state, cookie, operation, metadata);
    return noErr;
}
bool validLevels(FTNativeLevels levels) noexcept {
    return levels.revision != 0 && std::isfinite(levels.target_gain) && levels.target_gain >= 0 &&
           std::isfinite(levels.loudness_volume) && levels.loudness_volume >= 0 &&
           levels.loudness_volume <= 1;
}
FTNativeLevels levelsOf(const FTNativeOutputState &state) noexcept {
    return {state.revision, state.target_gain, state.muted, state.processing.loudness_volume};
}
bool validLayout(const StereoLayout &layout) noexcept {
    return layout.nativePackedFloat32 && std::isfinite(layout.sampleRate) &&
           layout.sampleRate >= 8000 && layout.sampleRate <= 384000 &&
           ((layout.bufferCount == 1 && layout.channels[0] == 2) ||
            (layout.bufferCount == 2 && layout.channels[0] == 1 && layout.channels[1] == 1));
}
bool sameLayout(const StereoLayout &a, const StereoLayout &b) noexcept {
    return a.sampleRate == b.sampleRate && a.bufferCount == b.bufferCount &&
           a.channels == b.channels && a.nativePackedFloat32 == b.nativePackedFloat32;
}
bool validCertificate(const FormatCertificate &value, const OutputDevice &output,
                      const TapDescription &tap) noexcept {
    return validLayout(value.input) && validLayout(value.output) && value.onlyOwnedTapInput &&
           value.intendedPhysicalOutput && value.clockDeviceUID == output.uid &&
           value.clockSourceUID == output.uid && value.ioStreamsEnabled &&
           value.maximumFrames > 0 && value.maximumFrames <= 65536 &&
           value.subTap != kAudioObjectUnknown &&
           value.subTapDriftCompensation == expectedDriftCompensation(output) &&
           value.subTapDriftQuality == kAudioAggregateDriftCompensationHighQuality &&
           value.input.sampleRate == value.output.sampleRate &&
           value.output.sampleRate == output.output.sampleRate &&
           output.output.sampleRate == output.nominalSampleRate &&
           tap.format.mSampleRate == value.input.sampleRate && tap.format.mChannelsPerFrame == 2 &&
           nativeFloat32Format(tap.format);
}
void copyStats(const RenderState &state, FTNativeRouteSnapshot &snapshot) noexcept {
    snapshot.applied_revision = state.realtime.appliedRevision.load(std::memory_order_acquire);
    snapshot.levels_revision = state.realtime.levelsRevision.load(std::memory_order_acquire);
    snapshot.processing_revision =
        state.realtime.processingRevision.load(std::memory_order_acquire);
    snapshot.callback_count = state.realtime.callbacks.load(std::memory_order_relaxed);
    snapshot.callback_error_count = state.realtime.callbackErrors.load(std::memory_order_relaxed);
    snapshot.peak = std::bit_cast<float>(state.realtime.peak.load(std::memory_order_acquire));
    snapshot.failure = unpackError(state.realtime.errorWord.load(std::memory_order_acquire));
}
} // namespace
} // namespace finetune::runtime

struct FTNativeRoute {
    finetune::runtime::HalAPI api;
    finetune::runtime::OutputDevice physical;
    finetune::runtime::TapDescription tapDescription;
    std::vector<AudioObjectID> processes;
    std::vector<std::int32_t> pids;
    std::vector<finetune::runtime::Listener> listeners;
    std::unique_ptr<finetune::runtime::RenderState> render;
    finetune::runtime::CallbackCookie cookie;
    finetune::runtime::OwnedProcessing desired;
    AudioObjectID tap = kAudioObjectUnknown, aggregate = kAudioObjectUnknown;
    std::string unresolvedAggregateUID;
    AudioDeviceIOProcID io = nullptr;
    FTNativePhase phase = FT_NATIVE_PREPARED;
    FTNativeError primary{}, cleanup{};
    FTNativeRouteSnapshot archive{};
    FTNativeTimingSnapshot timingArchive{};
    FTNativeInvalidationSnapshot invalidationArchive{};
    std::uint64_t accepted = 0;
    unsigned disconnectedCleanupPolls = 0;
    std::atomic<bool> cancelled{false};
    bool startAttempted = false, stopped = false, aggregateDestroyRequested = false;
};

namespace finetune::runtime {
namespace {
FTNativeRoute *allocateOwner() {
    std::lock_guard lock(ownersWriter);
    for (auto &entry : owners)
        if (!entry) {
            entry = new (std::nothrow) FTNativeRoute;
            return entry;
        }
    return nullptr;
}
void releaseOwner(FTNativeRoute *route) {
    std::lock_guard lock(ownersWriter);
    for (auto &entry : owners)
        if (entry == route) {
            entry = nullptr;
            delete route;
            return;
        }
}
FTNativeResult fail(FTNativeError value, FTNativeError *output) noexcept {
    if (output)
        *output = value;
    return FT_NATIVE_FAILED;
}
FTNativeError binding(FTNativeRoute &route) {
    if (route.cancelled.load(std::memory_order_acquire))
        return failure(FT_NATIVE_CANCELLED, FT_NATIVE_INPUT);
    if (!route.render || route.render->control.invalidated.load(std::memory_order_acquire))
        return failure(FT_NATIVE_BINDING_CHANGED, FT_NATIVE_CERTIFY_FORMAT);
    for (std::size_t i = 0; i < route.processes.size(); ++i) {
        std::int32_t pid = 0;
        const auto status = route.api.processPID(route.api.context, route.processes[i], pid);
        if (status != noErr || pid <= 0 || pid != route.pids[i] || pid == getpid()) {
            const auto error =
                failure(FT_NATIVE_BINDING_CHANGED, FT_NATIVE_RESOLVE_PROCESS, status);
            route.primary = error;
            route.phase = FT_NATIVE_ROUTE_FAILED;
            route.render->control.permit.store(false, std::memory_order_release);
            route.render->realtime.peak.store(0, std::memory_order_relaxed);
            route.render->control.invalidated.store(true, std::memory_order_release);
            callbackSlots.close(
                route.cookie); // The observer, not its caller, closes stale admission.
            return error;
        }
    }
    return {};
}
FTNativeError update(FTNativeRoute &route, const FTNativeOutputState &state) {
    if (!validLevels(levelsOf(state)))
        return failure(FT_NATIVE_FAILURE, FT_NATIVE_INPUT, invalidInput);
    if (state.revision < route.accepted)
        return failure(FT_NATIVE_CANCELLED, FT_NATIVE_INPUT);
    if (auto error = binding(route); error.kind != FT_NATIVE_NO_FAILURE)
        return error;
    route.render->control.commands.collect();
    if (state.revision == route.accepted)
        return {};
    OwnedProcessing desired;
    if (!OwnedProcessing::copy(state.processing, desired))
        return failure(FT_NATIVE_FAILURE, FT_NATIVE_INPUT, invalidInput);
    auto candidate = std::unique_ptr<StageCommand>(new (std::nothrow) StageCommand);
    if (!candidate)
        return failure(FT_NATIVE_UNAVAILABLE, FT_NATIVE_PREPARE_DSP);
    if (auto error =
            prepareStages(&route.desired, desired, route.render->control.format.input.sampleRate,
                          candidate->stages);
        error.kind != FT_NATIVE_NO_FAILURE)
        return error;
    if (auto error = binding(route); error.kind != FT_NATIVE_NO_FAILURE)
        return error;
    candidate->revision = state.revision;
    candidate->fullLevels = levelsOf(state);
    route.render->control.commands.publish(std::move(candidate));
    route.desired = desired;
    route.accepted = state.revision;
    return {};
}
// Aggregate identity can outlive a different active backing member: Core Audio may restart
// the same private aggregate against another physical device after the original is
// deactivated. Verify the active member itself, not only configured membership.
FTNativeError activeOutputError(FTNativeRoute &route) {
    std::vector<AudioObjectID> members;
    const auto status = route.api.activeSubDevices(route.api.context, route.aggregate, members);
    if (status != noErr)
        return failure(FT_NATIVE_FAILURE, FT_NATIVE_CERTIFY_FORMAT, status);
    if (members.size() != 1 || members.front() != route.physical.id)
        return failure(FT_NATIVE_BINDING_CHANGED, FT_NATIVE_CERTIFY_FORMAT,
                       FT_NATIVE_ACTIVE_OUTPUT_MISMATCH);
    return {};
}
FTNativeError recheck(FTNativeRoute &route) {
    if (auto error = binding(route); error.kind != FT_NATIVE_NO_FAILURE)
        return error;
    OutputDevice current;
    if (auto error =
            route.api.inspectOutput(route.api.context, route.physical.uid.c_str(), current);
        error.kind != FT_NATIVE_NO_FAILURE)
        return error;
    if (current.id != route.physical.id || current.uid != route.physical.uid ||
        current.inputChannels != 0 || !current.stereoOrderKnown || current.aggregate ||
        !sameLayout(current.output, route.physical.output) ||
        current.nominalSampleRate != route.physical.nominalSampleRate)
        return failure(FT_NATIVE_BINDING_CHANGED, FT_NATIVE_RESOLVE_OUTPUT);
    TapDescription tap;
    auto status = route.api.inspectTap(route.api.context, route.tap, tap);
    if (status != noErr)
        return failure(FT_NATIVE_BINDING_CHANGED, FT_NATIVE_READ_TAP, status);
    if (auto error = activeOutputError(route); error.kind != FT_NATIVE_NO_FAILURE)
        return error;
    FormatCertificate currentFormat;
    status = route.api.certify(route.api.context, route.aggregate, route.io, current, tap,
                               currentFormat);
    if (status != noErr || !validCertificate(currentFormat, current, tap) ||
        !sameLayout(currentFormat.input, route.render->control.format.input) ||
        !sameLayout(currentFormat.output, route.render->control.format.output) ||
        currentFormat.maximumFrames > route.render->control.format.maximumFrames ||
        currentFormat.subTap != route.render->control.format.subTap ||
        currentFormat.hasVariableBufferFrames !=
            route.render->control.format.hasVariableBufferFrames ||
        currentFormat.inputStreams != route.render->control.format.inputStreams ||
        currentFormat.outputStreams != route.render->control.format.outputStreams)
        return failure(FT_NATIVE_BINDING_CHANGED, FT_NATIVE_CERTIFY_FORMAT, status);
    return binding(route);
}
FTNativeError start(FTNativeRoute &route, const FTNativeOutputState &state, bool permitted) {
    if (route.startAttempted)
        return failure(FT_NATIVE_FAILURE, FT_NATIVE_START, invalidInput);
    if (auto error = update(route, state); error.kind != FT_NATIVE_NO_FAILURE)
        return error;
    if (auto error = recheck(route); error.kind != FT_NATIVE_NO_FAILURE)
        return error;
    auto &render = *route.render;
    FTNativeLevels latest = levelsOf(state), fast{};
    if (render.control.levels.tryRead(fast) && fast.revision >= latest.revision)
        latest = fast;
    // Quiescent before Start: seed latest target without changing stage history or adding a
    // gain setter to the DSP public boundary. No unity/zero default reaches the first frame.
    std::unique_ptr<FTPipeline, decltype(&ft_pipeline_destroy)> seeded(
        ft_pipeline_create(latest.target_gain), ft_pipeline_destroy);
    if (!seeded)
        return failure(FT_NATIVE_UNAVAILABLE, FT_NATIVE_PREPARE_DSP);
    PreparedPipelineStages transfer;
    transfer.changedMask = PreparedPipelineStages::allChanged;
    finetune::native::swapPreparedPipelineStages(render.control.pipeline.get(), transfer);
    finetune::native::swapPreparedPipelineStages(seeded.get(), transfer);
    render.control.pipeline.swap(seeded);
    render.control.commands.apply(render.control.pipeline.get(), render.realtime.installedRevision,
                                  render.realtime.cachedFullLevels);
    render.control.commands.collect(); // NRT, before any active audio callback.
    render.control.minimumRevision.store(state.revision, std::memory_order_release);
    render.control.permit.store(permitted, std::memory_order_release);
    render.control.ready.store(true, std::memory_order_release);
    route.startAttempted = true;
    const auto status = route.api.start(route.api.context, route.aggregate, route.io);
    if (status != noErr) {
        render.control.permit.store(false, std::memory_order_release);
        return failure(FT_NATIVE_FAILURE, FT_NATIVE_START, status);
    }
    route.phase = permitted ? FT_NATIVE_COMMITTED : FT_NATIVE_STARTED;
    return binding(route);
}
OSStatus addWatch(FTNativeRoute &route, AudioObjectID object, AudioObjectPropertySelector selector,
                  AudioObjectPropertyScope scope = kAudioObjectPropertyScopeGlobal) {
    const Listener listener{object, {selector, scope, kAudioObjectPropertyElementMain}};
    const auto status = route.api.addListener(route.api.context, object, listener.property,
                                              propertyChanged, route.cookie.opaque());
    if (status == noErr)
        route.listeners.push_back(listener);
    return status;
}
FTNativeError installListeners(FTNativeRoute &route) {
    auto add = [&](AudioObjectID object, AudioObjectPropertySelector selector,
                   AudioObjectPropertyScope scope = kAudioObjectPropertyScopeGlobal) {
        return addWatch(route, object, selector, scope);
    };
    for (auto object : route.processes)
        if (const auto status = add(object, kAudioProcessPropertyPID); status != noErr)
            return failure(FT_NATIVE_FAILURE, FT_NATIVE_INSTALL_LISTENERS, status);
    for (auto object : {route.physical.id, route.aggregate}) {
        if (const auto status = add(object, kAudioDevicePropertyDeviceIsAlive); status != noErr)
            return failure(FT_NATIVE_FAILURE, FT_NATIVE_INSTALL_LISTENERS, status);
        for (auto scope : {kAudioObjectPropertyScopeInput, kAudioObjectPropertyScopeOutput}) {
            for (auto selector : std::array<AudioObjectPropertySelector, 2>{
                     kAudioDevicePropertyStreams, kAudioDevicePropertyStreamConfiguration})
                if (const auto status = add(object, selector, scope); status != noErr)
                    return failure(FT_NATIVE_FAILURE, FT_NATIVE_INSTALL_LISTENERS, status);
        }
    }
    if (const auto status = add(route.physical.id, kAudioDevicePropertyNominalSampleRate);
        status != noErr)
        return failure(FT_NATIVE_FAILURE, FT_NATIVE_INSTALL_LISTENERS, status);
    if (const auto status = add(route.physical.id, kAudioDevicePropertyPreferredChannelsForStereo,
                                kAudioObjectPropertyScopeOutput);
        status != noErr)
        return failure(FT_NATIVE_FAILURE, FT_NATIVE_INSTALL_LISTENERS, status);
    if (const auto status = add(route.tap, kAudioTapPropertyFormat); status != noErr)
        return failure(FT_NATIVE_FAILURE, FT_NATIVE_INSTALL_LISTENERS, status);
    if (route.render->control.format.hasVariableBufferFrames) {
        if (const auto status =
                add(route.aggregate, kAudioDevicePropertyUsesVariableBufferFrameSizes);
            status != noErr)
            return failure(FT_NATIVE_FAILURE, FT_NATIVE_INSTALL_LISTENERS, status);
    }
    // This route's private tap policy is immutable after creation; observe its composition
    // and the active backing member, which can change without a new aggregate identity.
    for (auto selector : std::array<AudioObjectPropertySelector, 7>{
             kAudioAggregateDevicePropertyComposition, kAudioAggregateDevicePropertyTapList,
             kAudioAggregateDevicePropertySubTapList,
             kAudioAggregateDevicePropertyFullSubDeviceList,
             kAudioAggregateDevicePropertyActiveSubDeviceList,
             kAudioAggregateDevicePropertyMainSubDevice, kAudioDevicePropertyBufferFrameSize})
        if (const auto status = add(route.aggregate, selector); status != noErr)
            return failure(FT_NATIVE_FAILURE, FT_NATIVE_INSTALL_LISTENERS, status);
    auto streams = route.physical.outputStreams;
    streams.insert(streams.end(), route.render->control.format.inputStreams.begin(),
                   route.render->control.format.inputStreams.end());
    streams.insert(streams.end(), route.render->control.format.outputStreams.begin(),
                   route.render->control.format.outputStreams.end());
    for (auto stream : streams) {
        for (auto selector :
             {kAudioStreamPropertyVirtualFormat, kAudioStreamPropertyStartingChannel})
            if (const auto status = add(stream, selector); status != noErr)
                return failure(FT_NATIVE_FAILURE, FT_NATIVE_INSTALL_LISTENERS, status);
    }
    return {};
}
} // namespace

// The resolved physical output must be exactly the requested, non-aggregate, output-only stereo
// device in a settled format. Returning the failing condition keeps a field failure attributable
// after the device state changed; 0 means the device passed every check.
std::int32_t rejectedOutput(const OutputDevice &physical, const char *requestedUID) {
    if (physical.id == 0 || physical.uid != requestedUID)
        return FT_NATIVE_OUTPUT_IDENTITY_MISMATCH;
    if (physical.inputChannels != 0)
        return FT_NATIVE_OUTPUT_CAPTURE_CHANNELS;
    if (physical.aggregate)
        return FT_NATIVE_OUTPUT_AGGREGATE;
    if (!physical.stereoOrderKnown)
        return FT_NATIVE_OUTPUT_STEREO_ORDER;
    if (!validLayout(physical.output))
        return FT_NATIVE_OUTPUT_LAYOUT;
    if (physical.nominalSampleRate != physical.output.sampleRate)
        return FT_NATIVE_OUTPUT_RATE_MISMATCH;
    return 0;
}

FTNativeResult prepareWithHal(const FTNativeRouteRequest *request, FTNativeRoute **output,
                              FTNativeError *error, const HalAPI &api) {
    if (output)
        *output = nullptr;
    if (error)
        *error = {};
    if (!request || !output)
        return fail(failure(FT_NATIVE_FAILURE, FT_NATIVE_INPUT, invalidInput), error);
    if (request->capture_session == 0)
        return fail(failure(FT_NATIVE_CAPTURE_NOT_REQUESTED, FT_NATIVE_INPUT), error);
    if (!api.hasCaptureUsageDescription(api.context))
        return fail(failure(FT_NATIVE_UNAVAILABLE, FT_NATIVE_USAGE_DESCRIPTION), error);
    if (!request->output_uid || !*request->output_uid || !request->process_objects ||
        request->process_count == 0 || request->process_count > 256 ||
        request->process_revision == 0 || request->route_generation == 0 ||
        !validLevels(levelsOf(request->initial_state)))
        return fail(failure(FT_NATIVE_FAILURE, FT_NATIVE_INPUT, invalidInput), error);
    OwnedProcessing desired;
    if (!OwnedProcessing::copy(request->initial_state.processing, desired))
        return fail(failure(FT_NATIVE_FAILURE, FT_NATIVE_INPUT, invalidInput), error);
    std::vector<AudioObjectID> selected(request->process_objects,
                                        request->process_objects + request->process_count);
    auto sorted = selected;
    std::sort(sorted.begin(), sorted.end());
    if (sorted.front() == 0 || std::adjacent_find(sorted.begin(), sorted.end()) != sorted.end())
        return fail(failure(FT_NATIVE_FAILURE, FT_NATIVE_RESOLVE_PROCESS, invalidInput), error);
    std::vector<std::int32_t> pids(selected.size());
    for (std::size_t i = 0; i < selected.size(); ++i) {
        const auto status = api.processPID(api.context, selected[i], pids[i]);
        if (status != noErr || pids[i] <= 0)
            return fail(failure(FT_NATIVE_BINDING_CHANGED, FT_NATIVE_RESOLVE_PROCESS, status),
                        error);
        if (pids[i] == getpid())
            return fail(failure(FT_NATIVE_UNSUPPORTED, FT_NATIVE_RESOLVE_PROCESS, invalidInput),
                        error);
    }
    OutputDevice physical;
    if (auto problem = api.inspectOutput(api.context, request->output_uid, physical);
        problem.kind != FT_NATIVE_NO_FAILURE)
        return fail(problem, error);
    if (const auto rejection = rejectedOutput(physical, request->output_uid); rejection != 0)
        return fail(failure(FT_NATIVE_UNSUPPORTED, FT_NATIVE_RESOLVE_OUTPUT, rejection), error);
    auto *route = allocateOwner();
    if (!route)
        return fail(failure(FT_NATIVE_UNAVAILABLE, FT_NATIVE_INPUT), error);
    route->api = api;
    route->physical = std::move(physical);
    route->processes = std::move(selected);
    route->pids = std::move(pids);
    route->desired = desired;
    auto abort = [&](FTNativeError problem) {
        route->primary = problem;
        route->phase = FT_NATIVE_ROUTE_FAILED;
        FTNativeError cleanup{};
        const auto result = ft_native_route_retire(route, &cleanup);
        if (result == FT_NATIVE_OK) {
            ft_native_route_release(route);
        } else
            *output = route;
        return fail(problem, error);
    };
    auto status = api.createTap(api.context, route->processes.data(),
                                static_cast<UInt32>(route->processes.size()), route->tap);
    if (status != noErr)
        return abort(failure(FT_NATIVE_FAILURE, FT_NATIVE_CREATE_TAP, status));
    if (route->tap == 0)
        return abort(
            failure(FT_NATIVE_BINDING_CHANGED, FT_NATIVE_CREATE_TAP, FT_NATIVE_TAP_NOT_FOUND));
    status = api.inspectTap(api.context, route->tap, route->tapDescription);
    if (status != noErr)
        return abort(failure(FT_NATIVE_FAILURE, FT_NATIVE_READ_TAP, status));
    if (route->tapDescription.uid.empty() || !nativeFloat32Format(route->tapDescription.format) ||
        route->tapDescription.format.mChannelsPerFrame != 2)
        return abort(failure(FT_NATIVE_UNSUPPORTED, FT_NATIVE_READ_TAP, invalidFormat));
    // Rate compatibility depends on the output binding, which can change with Bluetooth profiles.
    if (route->tapDescription.format.mSampleRate != route->physical.output.sampleRate)
        return abort(failure(FT_NATIVE_UNSUPPORTED, FT_NATIVE_CERTIFY_FORMAT, invalidFormat));
    status = api.createAggregate(api.context, route->physical, route->tapDescription.uid.c_str(),
                                 route->aggregate, route->unresolvedAggregateUID);
    if (route->aggregate)
        route->unresolvedAggregateUID.clear();
    if (status != noErr || route->aggregate == 0)
        return abort(failure(FT_NATIVE_FAILURE, FT_NATIVE_CREATE_AGGREGATE, status));
    route->render.reset(new (std::nothrow) RenderState(levelsOf(request->initial_state)));
    if (!route->render)
        return abort(failure(FT_NATIVE_UNAVAILABLE, FT_NATIVE_PREPARE_DSP));
    {
        std::lock_guard lock(registryWriter);
        route->cookie = callbackSlots.publish(route->render.get());
    }
    if (!route->cookie.valid())
        return abort(failure(FT_NATIVE_UNAVAILABLE, FT_NATIVE_PREPARE_DSP));
    status = api.createIOProc(api.context, route->aggregate, audioCallback, route->cookie.opaque(),
                              route->io);
    if (status != noErr || !route->io)
        return abort(failure(FT_NATIVE_FAILURE, FT_NATIVE_CREATE_IOPROC, status));
    status = api.certify(api.context, route->aggregate, route->io, route->physical,
                         route->tapDescription, route->render->control.format);
    if (status != noErr)
        return abort(failure(FT_NATIVE_FAILURE, FT_NATIVE_CERTIFY_FORMAT, status));
    auto &render = *route->render;
    if (!validCertificate(render.control.format, route->physical, route->tapDescription))
        return abort(failure(FT_NATIVE_UNSUPPORTED, FT_NATIVE_CERTIFY_FORMAT, invalidFormat));
    if (auto problem = activeOutputError(*route); problem.kind != FT_NATIVE_NO_FAILURE)
        return abort(problem);
    const bool needsInputScratch = render.control.format.input.bufferCount != 1;
    if (needsInputScratch)
        render.control.input.reset(
            new (std::nothrow) float[render.control.format.maximumFrames * 2]);
    render.control.output.reset(new (std::nothrow) float[render.control.format.maximumFrames * 2]);
    render.control.pipeline.reset(ft_pipeline_create(request->initial_state.target_gain));
    if ((needsInputScratch && !render.control.input) || !render.control.output ||
        !render.control.pipeline)
        return abort(failure(FT_NATIVE_UNAVAILABLE, FT_NATIVE_PREPARE_DSP));
    PreparedPipelineStages initial;
    if (auto problem =
            prepareStages(nullptr, desired, render.control.format.input.sampleRate, initial);
        problem.kind != FT_NATIVE_NO_FAILURE)
        return abort(problem);
    finetune::native::swapPreparedPipelineStages(render.control.pipeline.get(), initial);
    render.realtime.installedRevision = request->initial_state.revision;
    render.control.aggregate = route->aggregate;
    render.control.coefficient = finetune::dsp::timeConstantCoefficient(
        30, 1000.0F / static_cast<float>(render.control.format.input.sampleRate));
    route->accepted = request->initial_state.revision;
    if (auto problem = installListeners(*route); problem.kind != FT_NATIVE_NO_FAILURE)
        return abort(problem);
    if (auto problem = recheck(*route); problem.kind != FT_NATIVE_NO_FAILURE)
        return abort(problem);
    *output = route;
    return FT_NATIVE_OK;
}
} // namespace finetune::runtime

using namespace finetune::runtime;
extern "C" FTNativeResult ft_native_route_prepare(const FTNativeRouteRequest *request,
                                                  FTNativeRoute **route, FTNativeError *failure) {
    return prepareWithHal(request, route, failure, systemHalAPI());
}
extern "C" FTNativeResult ft_native_route_update(FTNativeRoute *route,
                                                 const FTNativeOutputState *state,
                                                 FTNativeError *error) {
    if (!route || !state)
        return fail(failure(FT_NATIVE_FAILURE, FT_NATIVE_INPUT, invalidInput), error);
    if (error)
        *error = {};
    const auto problem = update(*route, *state);
    return problem.kind == FT_NATIVE_NO_FAILURE ? FT_NATIVE_OK : fail(problem, error);
}
extern "C" FTNativeResult ft_native_route_start_muted(FTNativeRoute *route,
                                                      const FTNativeOutputState *state,
                                                      FTNativeError *error) {
    if (!route || !state)
        return fail(failure(FT_NATIVE_FAILURE, FT_NATIVE_INPUT, invalidInput), error);
    if (error)
        *error = {};
    const auto problem = start(*route, *state, false);
    if (problem.kind == FT_NATIVE_NO_FAILURE)
        return FT_NATIVE_OK;
    route->primary = problem;
    route->phase = FT_NATIVE_ROUTE_FAILED;
    ft_native_route_cancel(route);
    return fail(problem, error);
}
extern "C" FTNativeResult ft_native_route_commit(FTNativeRoute *route,
                                                 const FTNativeOutputState *state,
                                                 FTNativeError *error) {
    if (!route || !state)
        return fail(failure(FT_NATIVE_FAILURE, FT_NATIVE_INPUT, invalidInput), error);
    if (error)
        *error = {};
    FTNativeError problem{};
    if (!route->startAttempted)
        problem = start(*route, *state, true);
    else {
        problem = update(*route, *state);
        if (problem.kind == FT_NATIVE_NO_FAILURE &&
            !route->render->realtime.armed.load(std::memory_order_acquire))
            problem = failure(FT_NATIVE_UNAVAILABLE, FT_NATIVE_START, invalidInput);
        if (problem.kind == FT_NATIVE_NO_FAILURE)
            // An armed silent route may have survived an unnoticed topology change; verify the
            // active output member read-only instead of rewriting stream usage on running IO.
            problem = activeOutputError(*route);
        if (problem.kind == FT_NATIVE_NO_FAILURE) {
            route->render->control.minimumRevision.store(state->revision,
                                                         std::memory_order_release);
            route->render->control.permit.store(true, std::memory_order_release);
            route->phase = FT_NATIVE_COMMITTED;
        }
    }
    if (problem.kind == FT_NATIVE_NO_FAILURE)
        return FT_NATIVE_OK;
    route->primary = problem;
    route->phase = FT_NATIVE_ROUTE_FAILED;
    ft_native_route_cancel(route);
    return fail(problem, error);
}
extern "C" FTNativeResult ft_native_route_request_levels(FTNativeRoute *route,
                                                         FTNativeLevels levels) {
    if (!route || !validLevels(levels) || route->cancelled.load(std::memory_order_acquire))
        return FT_NATIVE_FAILED;
    auto lease = callbackSlots.enter(route->cookie);
    if (!lease)
        return FT_NATIVE_FAILED;
    static_cast<RenderState *>(lease.context())->control.levels.publish(levels);
    return FT_NATIVE_OK;
}
extern "C" void ft_native_route_cancel(FTNativeRoute *route) {
    if (!route)
        return;
    route->cancelled.store(true, std::memory_order_release);
    auto lease = callbackSlots.enter(route->cookie);
    if (lease)
        static_cast<RenderState *>(lease.context())
            ->control.permit.store(false, std::memory_order_release);
    callbackSlots.close(route->cookie);
}
extern "C" FTNativeResult ft_native_route_snapshot(const FTNativeRoute *route,
                                                   FTNativeRouteSnapshot *snapshot) {
    if (!route || !snapshot)
        return FT_NATIVE_FAILED;
    *snapshot = route->archive;
    snapshot->phase = route->phase;
    snapshot->accepted_revision = route->accepted;
    if (route->render) {
        // Same serialized NRT lane; never the caller MainActor.
        route->render->control.commands.collect();
        const bool invalidated = route->render->control.invalidated.load(std::memory_order_acquire);
        const bool firstApplied =
            route->render->realtime.firstApplied.load(std::memory_order_acquire);
        const bool armed = route->render->realtime.armed.load(std::memory_order_acquire);
        copyStats(*route->render,
                  *snapshot); // Acquiring firstApplied precedes its revision/stat reads.
        if (route->phase != FT_NATIVE_RETIRING && route->phase != FT_NATIVE_RETIRED &&
            route->phase != FT_NATIVE_ROUTE_FAILED) {
            if (invalidated)
                snapshot->phase = FT_NATIVE_ROUTE_FAILED;
            else if (firstApplied)
                snapshot->phase = FT_NATIVE_FIRST_APPLIED;
            else if (route->phase != FT_NATIVE_COMMITTED && armed)
                snapshot->phase = FT_NATIVE_ARMED;
        }
    }
    if (route->primary.kind != FT_NATIVE_NO_FAILURE)
        snapshot->failure = route->primary;
    snapshot->cleanup_failure = route->cleanup;
    return FT_NATIVE_OK;
}
extern "C" FTNativeResult ft_native_route_enable_timing(FTNativeRoute *route,
                                                        FTNativeError *error) {
    if (error)
        *error = {};
    if (!route || !route->render || route->startAttempted || route->phase != FT_NATIVE_PREPARED ||
        route->cancelled.load(std::memory_order_acquire))
        return fail(failure(FT_NATIVE_FAILURE, FT_NATIVE_INPUT, invalidInput), error);
    if (!route->render->realtime.timing.enable(route->render->control.format.output.sampleRate))
        return fail(failure(FT_NATIVE_UNAVAILABLE, FT_NATIVE_INPUT, invalidInput), error);
    return FT_NATIVE_OK;
}
extern "C" FTNativeResult ft_native_route_timing_snapshot(const FTNativeRoute *route,
                                                          FTNativeTimingSnapshot *snapshot) {
    if (!route || !snapshot)
        return FT_NATIVE_FAILED;
    *snapshot = route->render ? route->render->realtime.timing.snapshot() : route->timingArchive;
    return FT_NATIVE_OK;
}
extern "C" FTNativeResult ft_native_route_observe_hal(const FTNativeRoute *route,
                                                      FTNativeHALObservation *observation) {
    if (!route || !observation || !route->api.observe || !route->aggregate ||
        route->aggregateDestroyRequested || !route->tap || !route->render ||
        !route->render->realtime.timing.isEnabled())
        return FT_NATIVE_FAILED;
    route->api.observe(route->aggregate, route->tap, route->physical, route->tapDescription,
                       route->processes, route->pids, *observation);
    return FT_NATIVE_OK;
}
extern "C" FTNativeResult ft_native_route_invalidation(const FTNativeRoute *route,
                                                       FTNativeInvalidationSnapshot *snapshot) {
    if (!route || !snapshot)
        return FT_NATIVE_FAILED;
    *snapshot = route->render ? invalidationSnapshot(*route->render) : route->invalidationArchive;
    return FT_NATIVE_OK;
}
extern "C" FTNativeResult ft_native_route_retire(FTNativeRoute *route, FTNativeError *error) {
    if (!route)
        return fail(failure(FT_NATIVE_FAILURE, FT_NATIVE_INPUT, invalidInput), error);
    if (error)
        *error = {};
    if (route->phase == FT_NATIVE_RETIRED)
        return FT_NATIVE_OK;
    const bool abortingPrepare = route->phase == FT_NATIVE_ROUTE_FAILED;
    ft_native_route_cancel(route);
    route->phase = FT_NATIVE_RETIRING;
    if (route->render) {
        if (route->cookie.valid()) {
            ReclaimResult result;
            {
                std::lock_guard lock(registryWriter);
                result = callbackSlots.reclaim(route->cookie);
            }
            if (result.state == ReclaimState::pendingReaders)
                return FT_NATIVE_PENDING;
            if (result.state != ReclaimState::reclaimed)
                return fail(failure(FT_NATIVE_FAILURE, FT_NATIVE_INPUT, invalidInput), error);
        }
        copyStats(*route->render, route->archive);
        route->timingArchive = route->render->realtime.timing.snapshot();
        route->invalidationArchive = invalidationSnapshot(*route->render);
        route->render
            .reset(); // All DSP/stage/window/scratch destruction is NRT after actual reader-zero.
    }
    const auto confirmedAbsent = [&](AudioObjectID object) {
        bool present = true;
        return route->api.objectPresent(route->api.context, object, present) == noErr && !present;
    };
    auto cleanup = [&](OSStatus status, FTNativeOperation operation,
                       AudioObjectID object = kAudioObjectUnknown) {
        if (status == noErr || status == kAudioHardwareBadObjectError)
            return FT_NATIVE_OK;
        // The server may exit mid-retirement. Failed IPC does not certify resource loss;
        // confirm absence through HAL, or keep the owner while the connection recovers.
        if (status == MACH_SEND_INVALID_DEST) {
            if (object != kAudioObjectUnknown && confirmedAbsent(object))
                return FT_NATIVE_OK;
            // Existing retirement monitors poll pending work at 20 ms.
            constexpr unsigned maxDisconnectedPolls = 50;
            if (route->disconnectedCleanupPolls < maxDisconnectedPolls) {
                ++route->disconnectedCleanupPolls;
                return FT_NATIVE_PENDING;
            }
        }
        const auto problem = failure(FT_NATIVE_FAILURE, operation, status);
        if (route->cleanup.kind == FT_NATIVE_NO_FAILURE)
            route->cleanup = problem;
        return fail(problem, error);
    };
    // Device APIs can report !dev after external removal of our private aggregate.
    auto aggregateDeviceCleanup = [&](OSStatus status, FTNativeOperation operation) {
        if (status == kAudioHardwareBadDeviceError && confirmedAbsent(route->aggregate))
            return FT_NATIVE_OK;
        return cleanup(status, operation, route->aggregate);
    };
    if (route->startAttempted && !route->stopped && route->io) {
        const auto result = aggregateDeviceCleanup(
            route->api.stop(route->api.context, route->aggregate, route->io), FT_NATIVE_STOP);
        if (result != FT_NATIVE_OK)
            return result;
        route->stopped = true;
    }
    if (route->io) {
        const auto result = aggregateDeviceCleanup(
            route->api.destroyIOProc(route->api.context, route->aggregate, route->io),
            FT_NATIVE_DESTROY_IOPROC);
        if (result != FT_NATIVE_OK)
            return result;
        route->io = nullptr;
    }
    while (!route->listeners.empty()) {
        const auto listener = route->listeners.back();
        const auto result = cleanup(route->api.removeListener(route->api.context, listener.object,
                                                              listener.property, propertyChanged,
                                                              route->cookie.opaque()),
                                    FT_NATIVE_REMOVE_LISTENER, listener.object);
        if (result != FT_NATIVE_OK)
            return result;
        route->listeners.pop_back();
    }
    if (!route->unresolvedAggregateUID.empty()) {
        AudioObjectID recovered = kAudioObjectUnknown;
        const auto status =
            route->api.findAggregate(route->api.context, route->unresolvedAggregateUID, recovered);
        if (status != noErr) {
            // A bad object during enumeration may be an unrelated disappearing device.
            route->cleanup = failure(FT_NATIVE_FAILURE, FT_NATIVE_AWAIT_AGGREGATE_REMOVAL, status);
            return fail(route->cleanup, error);
        }
        // The client may still have the inventory that caused create to fail. Require a
        // fresh observation on the retirement lane before accepting an empty result.
        if (!recovered && abortingPrepare)
            return FT_NATIVE_PENDING;
        route->aggregate = recovered;
        route->unresolvedAggregateUID.clear();
    }
    if (route->aggregate) {
        if (!route->aggregateDestroyRequested) {
            const auto result = aggregateDeviceCleanup(
                route->api.destroyAggregate(route->api.context, route->aggregate),
                FT_NATIVE_DESTROY_AGGREGATE);
            if (result != FT_NATIVE_OK)
                return result;
            route->aggregateDestroyRequested = true;
        }
        bool present = true;
        const auto status = route->api.objectPresent(route->api.context, route->aggregate, present);
        const auto result = cleanup(status, FT_NATIVE_AWAIT_AGGREGATE_REMOVAL);
        if (result != FT_NATIVE_OK)
            return result;
        if (present)
            return FT_NATIVE_PENDING;
        route->aggregate = kAudioObjectUnknown;
    }
    if (route->tap) {
        const auto result = cleanup(route->api.destroyTap(route->api.context, route->tap),
                                    FT_NATIVE_DESTROY_TAP, route->tap);
        if (result != FT_NATIVE_OK)
            return result;
        route->tap = kAudioObjectUnknown;
    }
    route->phase = FT_NATIVE_RETIRED;
    return FT_NATIVE_OK;
}
extern "C" FTNativeResult ft_native_route_release(FTNativeRoute *route) {
    if (!route)
        return FT_NATIVE_FAILED;
    if (route->phase != FT_NATIVE_RETIRED)
        return FT_NATIVE_PENDING;
    releaseOwner(route);
    return FT_NATIVE_OK;
}
extern "C" FTNativeResult ft_native_describe_output(const char *uid,
                                                    FTNativeOutputDescription *description,
                                                    FTNativeError *error) {
    if (!uid || !*uid || !description)
        return fail(failure(FT_NATIVE_FAILURE, FT_NATIVE_INPUT, invalidInput), error);
    if (error)
        *error = {};
    OutputDevice device;
    const auto &api = systemHalAPI();
    if (auto problem = api.inspectOutput(api.context, uid, device);
        problem.kind != FT_NATIVE_NO_FAILURE)
        return fail(problem, error);
    *description = {device.id, device.inputChannels, device.outputChannels,
                    device.output.sampleRate,
                    validLayout(device.output) && device.stereoOrderKnown};
    return FT_NATIVE_OK;
}
