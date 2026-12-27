#pragma once

#include "CallbackSlots.hpp"
#include "CallbackTiming.hpp"
#include "CoherentLevels.hpp"
#include "HalAPI.hpp"
#include "PreparedState.hpp"
#include <array>
#include <atomic>
#include <bit>
#include <cmath>
#include <cstdint>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

namespace finetune::runtime {

static_assert(std::atomic<bool>::is_always_lock_free);

enum class RenderAdmission : std::uint8_t { preparing, muted, permitted, closed };
static_assert(std::atomic<RenderAdmission>::is_always_lock_free);

struct RenderState {
    // Control plane: installed or read by the serialized NRT owner and only read by callbacks
    // (aside from explicit invalidation). Keeping it on separate cache lines stops NRT reads
    // and rare writes from contesting the lines the callback dirties every period.
    struct alignas(128) Control {
        explicit Control(FTNativeLevels initial) noexcept : levels(initial) {}
        CoherentLevels levels;
        StateMailbox commands;
        std::unique_ptr<RoutePipelineGraph> pipeline;
        FormatCertificate format;
        std::unique_ptr<float[]> input, output;
        AudioObjectID aggregate = kAudioObjectUnknown;
        float coefficient = 1;
        std::atomic<RenderAdmission> admission{RenderAdmission::preparing};
        std::atomic<bool> invalidated{false};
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

constexpr std::int32_t invalidInput = -5100;
constexpr std::int32_t invalidFormat = -5101;
constexpr std::int32_t concurrentCallback = -5102;

extern CallbackSlots callbackSlots;
extern std::mutex registryWriter;

inline std::uint64_t packError(FTNativeError error) noexcept {
    return std::uint64_t{static_cast<std::uint32_t>(error.code)} |
           (std::uint64_t{static_cast<std::uint32_t>(error.operation)} << 32) |
           (std::uint64_t{static_cast<std::uint32_t>(error.kind)} << 48);
}

inline FTNativeError unpackError(std::uint64_t value) noexcept {
    return {static_cast<FTNativeFailureKind>((value >> 48) & 0xFF),
            static_cast<FTNativeOperation>((value >> 32) & 0xFFFF),
            std::bit_cast<std::int32_t>(static_cast<std::uint32_t>(value))};
}

inline FTNativeInvalidationSnapshot invalidationSnapshot(const RenderState &state) noexcept {
    if (!state.control.invalidationReady.load(std::memory_order_acquire))
        return {};
    return state.control.invalidation;
}

inline void copyStats(const RenderState &state, FTNativeRouteSnapshot &snapshot) noexcept {
    snapshot.transport_armed = state.realtime.armed.load(std::memory_order_acquire);
    snapshot.applied_revision = state.realtime.appliedRevision.load(std::memory_order_acquire);
    snapshot.levels_revision = state.realtime.levelsRevision.load(std::memory_order_acquire);
    snapshot.processing_revision =
        state.realtime.processingRevision.load(std::memory_order_acquire);
    snapshot.callback_count = state.realtime.callbacks.load(std::memory_order_relaxed);
    snapshot.callback_error_count = state.realtime.callbackErrors.load(std::memory_order_relaxed);
    snapshot.peak = std::bit_cast<float>(state.realtime.peak.load(std::memory_order_acquire));
    snapshot.failure = unpackError(state.realtime.errorWord.load(std::memory_order_acquire));
}

inline bool validLevels(FTNativeLevels levels) noexcept {
    return levels.revision != 0 && std::isfinite(levels.target_gain) && levels.target_gain >= 0 &&
           std::isfinite(levels.loudness_volume) && levels.loudness_volume >= 0 &&
           levels.loudness_volume <= 1;
}

inline FTNativeLevels levelsOf(const FTNativeOutputState &state) noexcept {
    return {state.revision, state.target_gain, state.muted, state.processing.loudness_volume};
}

inline bool validLayout(const StereoLayout &layout) noexcept {
    return layout.nativePackedFloat32 && std::isfinite(layout.sampleRate) &&
           layout.sampleRate >= 8000 && layout.sampleRate <= 384000 &&
           ((layout.bufferCount == 1 && layout.channels[0] == 2) ||
            (layout.bufferCount == 2 && layout.channels[0] == 1 && layout.channels[1] == 1));
}

inline bool sameLayout(const StereoLayout &a, const StereoLayout &b) noexcept {
    return a.sampleRate == b.sampleRate && a.bufferCount == b.bufferCount &&
           a.channels == b.channels && a.nativePackedFloat32 == b.nativePackedFloat32;
}

inline bool validCertificate(const FormatCertificate &value, const OutputDevice &output,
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

inline FTNativeResult fail(FTNativeError value, FTNativeError *output) noexcept {
    if (output)
        *output = value;
    return FT_NATIVE_FAILED;
}

OSStatus audioCallback(AudioObjectID device, const AudioTimeStamp *now,
                       const AudioBufferList *input, const AudioTimeStamp *inputTime,
                       AudioBufferList *output, const AudioTimeStamp *outputTime,
                       void *data) noexcept CA_REALTIME_API;
OSStatus propertyChanged(AudioObjectID object, UInt32 count,
                         const AudioObjectPropertyAddress *properties, void *data) noexcept;

FTNativeRoute *allocateOwner();
void releaseOwner(FTNativeRoute *route);
FTNativeError binding(FTNativeRoute &route);
FTNativeError updateRoute(FTNativeRoute &route, const FTNativeOutputState &state);
FTNativeError activeOutputError(FTNativeRoute &route);
FTNativeError publishAdmission(FTNativeRoute &route, std::uint64_t revision, bool permitted);
FTNativeError startRoute(FTNativeRoute &route, const FTNativeOutputState &state, bool permitted);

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
