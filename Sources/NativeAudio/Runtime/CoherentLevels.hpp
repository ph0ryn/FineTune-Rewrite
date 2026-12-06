#pragma once

#include "NativeAudioRuntime.h"
#include <atomic>
#include <bit>
#include <cstdint>

namespace finetune::runtime {

// One serialized non-RT producer. Payload fields are atomic too: unlike an ordinary
// non-atomic seqlock this has no C++ data race. RT makes ONE attempt and keeps its
// previous coherent tuple on interference; it never spins/waits for the producer.
class CoherentLevels {
  public:
    explicit CoherentLevels(FTNativeLevels initial) noexcept { publish(initial); }
    static_assert(std::atomic<std::uint64_t>::is_always_lock_free);
    static_assert(std::atomic<std::uint32_t>::is_always_lock_free);

    bool publish(FTNativeLevels value) noexcept {
        if (value.revision < producerRevision_) {
            return false;
        }
        // Odd sequence value closes admission; payload stores stay relaxed and are ordered by
        // a release fence so no reader can observe a payload update before the in-progress
        // marker, and a second release fence before the even value publishes the tuple.
        const auto begin = sequence_.load(std::memory_order_relaxed);
        sequence_.store(begin + 1, std::memory_order_relaxed);
        std::atomic_thread_fence(std::memory_order_release);
        gainMute_.store(std::uint64_t{std::bit_cast<std::uint32_t>(value.target_gain)} |
                            (std::uint64_t{value.muted ? 1U : 0U} << 32),
                        std::memory_order_relaxed);
        volume_.store(std::bit_cast<std::uint32_t>(value.loudness_volume),
                      std::memory_order_relaxed);
        revision_.store(value.revision, std::memory_order_relaxed);
        std::atomic_thread_fence(std::memory_order_release);
        sequence_.store(begin + 2, std::memory_order_relaxed);
        producerRevision_ = value.revision;
        return true;
    }

    bool tryRead(FTNativeLevels &output) const noexcept {
        const auto begin = sequence_.load(std::memory_order_acquire);
        if ((begin & 1U) != 0) {
            return false;
        }
        const auto gainMute = gainMute_.load(std::memory_order_relaxed);
        const auto volume = volume_.load(std::memory_order_relaxed);
        const auto revision = revision_.load(std::memory_order_relaxed);
        // One attempt only: a concurrent publication changes the sequence and is retried by a
        // later callback. The acq_rel fence is required in both directions: release keeps the
        // payload loads sequenced before the barrier, acquire keeps the validation load after it.
        std::atomic_thread_fence(std::memory_order_acq_rel);
        if (sequence_.load(std::memory_order_relaxed) != begin) {
            return false;
        }
        output = {revision, std::bit_cast<float>(static_cast<std::uint32_t>(gainMute)),
                  ((gainMute >> 32) & 1U) != 0, std::bit_cast<float>(volume)};
        return true;
    }

  private:
    std::atomic<std::uint64_t> sequence_{0};
    std::atomic<std::uint64_t> gainMute_{0};
    std::atomic<std::uint32_t> volume_{0};
    std::atomic<std::uint64_t> revision_{0};
    std::uint64_t producerRevision_ = 0; // Never touched by a callback.
};
} // namespace finetune::runtime
