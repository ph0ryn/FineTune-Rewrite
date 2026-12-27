#include "RouteState.hpp"
#include <algorithm>
#include <bit>
#include <cmath>
#include <cstring>

#if defined(__aarch64__)
#include <arm_neon.h>
#endif

namespace finetune::runtime {

// Trivial stable callback metadata is never destroyed/reallocated per route.
constinit CallbackSlots callbackSlots;
std::mutex registryWriter;

namespace {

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

void invalidate(RenderState &state, CallbackCookie cookie, FTNativeOperation operation,
                const FTNativeInvalidationSnapshot &metadata) noexcept {
    // Close render admission before diagnostics. The existing callback lease protects the
    // record through publication; reclamation still waits for this reader to leave.
    state.control.admission.store(RenderAdmission::closed, std::memory_order_release);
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

} // namespace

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
    const auto admission = state.control.admission.load(std::memory_order_acquire);
    if (admission == RenderAdmission::preparing || admission == RenderAdmission::closed) {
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
    const auto status = state.control.pipeline->process(
        {pipelineInput, inputFrames, 2}, {state.control.output.get(), outputFrames, 2},
        {state.realtime.cachedLevels.target_gain, state.control.coefficient, 0, 1});
    if (status != dsp::Status::ok) {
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
    const bool permitRequested =
        state.control.admission.load(std::memory_order_acquire) == RenderAdmission::permitted;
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

} // namespace finetune::runtime
