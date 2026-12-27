#pragma once

#include "../PreparedPipelineStages.hpp"
#include "AudioDSP/AutoEQ.hpp"
#include "HalAPI.hpp"
#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <cmath>
#include <memory>
#include <new>
#include <span>

namespace finetune::runtime {
using finetune::native::PreparedPipelineStages;
using finetune::native::RoutePipelineGraph;

struct OwnedProcessing {
    std::array<float, 10> eq{};
    bool hasEQ = false;
    std::array<FTBiquadFilter, 10> filters{};
    std::uint32_t filterCount = 0;
    bool hasProfile = false;
    double profileRate = 0;
    float preamp = 0;
    bool preampEnabled = false;
    FTLoudnessSettings equalizer{};
    bool compensationEnabled = false;
    float volume = 1;

    static bool copy(const FTNativeProcessingState &source, OwnedProcessing &result) noexcept {
        if (!((source.eq_gain_count == 0 && !source.eq_gains_db) ||
              (source.eq_gain_count == 10 && source.eq_gains_db)) ||
            !std::isfinite(source.loudness_volume) || source.loudness_volume < 0 ||
            source.loudness_volume > 1)
            return false;
        result.hasEQ = source.eq_gain_count != 0;
        if (result.hasEQ)
            std::copy_n(source.eq_gains_db, 10, result.eq.begin());
        result.hasProfile = source.has_profile;
        if (result.hasProfile) {
            if (source.profile_filter_count > 10 ||
                (source.profile_filter_count != 0 && !source.profile_filters))
                return false;
            result.filterCount = source.profile_filter_count;
            if (result.filterCount)
                std::copy_n(source.profile_filters, result.filterCount, result.filters.begin());
            result.profileRate = source.profile_optimized_rate;
            result.preamp = source.profile_preamp_db;
            result.preampEnabled = source.profile_preamp_enabled;
        }
        result.equalizer = source.loudness_equalizer;
        result.compensationEnabled = source.loudness_compensation_enabled;
        result.volume = source.loudness_volume;
        return true;
    }
    bool sameEQ(const OwnedProcessing &other) const noexcept {
        return hasEQ == other.hasEQ && (!hasEQ || eq == other.eq);
    }
    bool sameAutoEQ(const OwnedProcessing &other) const noexcept {
        if (hasProfile != other.hasProfile)
            return false;
        if (!hasProfile)
            return true;
        if (filterCount != other.filterCount || preampEnabled != other.preampEnabled ||
            std::bit_cast<std::uint64_t>(profileRate) !=
                std::bit_cast<std::uint64_t>(other.profileRate) ||
            (preampEnabled && preamp != other.preamp))
            return false;
        for (std::size_t i = 0; i < filterCount; ++i) {
            const auto &a = filters[i], &b = other.filters[i];
            if (a.type != b.type || a.frequency != b.frequency || a.gain_db != b.gain_db ||
                a.q != b.q)
                return false;
        }
        return true;
    }
    static auto equalizerValues(const FTLoudnessSettings &s) noexcept {
        return std::array{s.target_loudness_db,
                          s.max_boost_db,
                          s.max_cut_db,
                          s.compression_threshold_offset_db,
                          s.compression_ratio,
                          s.compression_knee_db,
                          s.analysis_window_ms,
                          s.analysis_hop_ms,
                          s.detector_attack_ms,
                          s.detector_release_ms,
                          s.gain_attack_ms,
                          s.gain_release_ms,
                          s.noise_floor_threshold_db,
                          s.low_level_max_boost_db};
    }
    bool sameEqualizer(const OwnedProcessing &other) const noexcept {
        return equalizer.enabled == other.equalizer.enabled &&
               (!equalizer.enabled ||
                equalizerValues(equalizer) == equalizerValues(other.equalizer));
    }
    bool sameCompensator(const OwnedProcessing &other) const noexcept {
        return compensationEnabled == other.compensationEnabled &&
               (!compensationEnabled || volume == other.volume);
    }
};

inline dsp::LoudnessSettings toDSPLoudnessSettings(const FTLoudnessSettings &s) noexcept {
    return {s.target_loudness_db,
            s.max_boost_db,
            s.max_cut_db,
            s.compression_threshold_offset_db,
            s.compression_ratio,
            s.compression_knee_db,
            s.analysis_window_ms,
            s.analysis_hop_ms,
            s.detector_attack_ms,
            s.detector_release_ms,
            s.gain_attack_ms,
            s.gain_release_ms,
            s.noise_floor_threshold_db,
            s.low_level_max_boost_db,
            s.enabled};
}

inline FTNativeError prepareStages(const OwnedProcessing *old, const OwnedProcessing &state,
                                   double rate, PreparedPipelineStages &output) {
    constexpr std::int32_t invalidConfigCode =
        static_cast<std::int32_t>(dsp::Status::invalidConfiguration);
    if (!old || !state.sameEQ(*old)) {
        output.changedMask |= PreparedPipelineStages::eqChanged;
        if (state.hasEQ) {
            if (!std::isfinite(rate) || rate <= 0)
                return failure(FT_NATIVE_UNSUPPORTED, FT_NATIVE_PREPARE_DSP, invalidConfigCode);
            const auto coefficients = dsp::graphicEQCoefficients(state.eq, rate);
            dsp::PreparedBiquad prepared;
            if (!std::all_of(coefficients.begin(), coefficients.end(),
                             [](double x) { return std::isfinite(x); }) ||
                dsp::prepareBiquad(coefficients, 2, prepared) != dsp::Status::ok)
                return failure(FT_NATIVE_UNSUPPORTED, FT_NATIVE_PREPARE_DSP, invalidConfigCode);
            output.eq.reset(new (std::nothrow) dsp::BiquadProcessor());
            if (!output.eq || output.eq->configure(prepared) != dsp::Status::ok)
                return failure(FT_NATIVE_UNSUPPORTED, FT_NATIVE_PREPARE_DSP, invalidConfigCode);
        }
    }
    if (!old || !state.sameAutoEQ(*old)) {
        output.changedMask |= PreparedPipelineStages::autoEQChanged;
        if (state.hasProfile) {
            std::array<dsp::FilterSpec, dsp::maxBiquadSections> specs{};
            for (std::size_t i = 0; i < state.filterCount; ++i) {
                specs[i] = {static_cast<dsp::FilterType>(state.filters[i].type),
                            state.filters[i].frequency, state.filters[i].gain_db,
                            state.filters[i].q};
            }
            dsp::PreparedBiquad prepared;
            if (dsp::prepareAutoEQ(std::span(specs).first(state.filterCount), rate,
                                   state.profileRate, state.preamp, state.preampEnabled, 2,
                                   prepared) != dsp::Status::ok)
                return failure(FT_NATIVE_UNSUPPORTED, FT_NATIVE_PREPARE_DSP, invalidConfigCode);
            output.autoEQ.reset(new (std::nothrow) dsp::BiquadProcessor());
            if (!output.autoEQ || output.autoEQ->configure(prepared) != dsp::Status::ok)
                return failure(FT_NATIVE_UNSUPPORTED, FT_NATIVE_PREPARE_DSP, invalidConfigCode);
        }
    }
    if (!old || !state.sameEqualizer(*old)) {
        output.changedMask |= PreparedPipelineStages::equalizerChanged;
        if (state.equalizer.enabled) {
            const auto dspSettings = toDSPLoudnessSettings(state.equalizer);
            const auto rateFloat = static_cast<float>(rate);
            if (!std::isfinite(rate) || rate < 8000 || rate > 768000 ||
                !dsp::validLoudnessSettings(dspSettings, rateFloat))
                return failure(FT_NATIVE_UNSUPPORTED, FT_NATIVE_PREPARE_DSP, invalidConfigCode);
            output.equalizer.reset(new (std::nothrow)
                                       dsp::LoudnessEqualizer(dspSettings, rateFloat));
            if (!output.equalizer || !output.equalizer->isValid())
                return failure(FT_NATIVE_UNSUPPORTED, FT_NATIVE_PREPARE_DSP, invalidConfigCode);
        }
    }
    if (!old || !state.sameCompensator(*old)) {
        output.changedMask |= PreparedPipelineStages::compensatorChanged;
        if (state.compensationEnabled) {
            if (!std::isfinite(rate) || rate < 8000 || rate > 768000)
                return failure(FT_NATIVE_UNSUPPORTED, FT_NATIVE_PREPARE_DSP, invalidConfigCode);
            output.compensator.reset(new (std::nothrow) dsp::LoudnessCompensator(rate));
            if (!output.compensator ||
                output.compensator->updateVolume(state.volume) != dsp::Status::ok)
                return failure(FT_NATIVE_UNSUPPORTED, FT_NATIVE_PREPARE_DSP, invalidConfigCode);
        }
    }
    return {};
}

struct StageCommand {
    PreparedPipelineStages stages;
    std::uint64_t revision = 0;
    FTNativeLevels
        fullLevels{}; // Immutable full-state fallback, never republished to the hot lane.
};

// SPSC pointer ownership. At most one pending and one consumed-retired package;
// producer fitting remains NRT, consumer does only swaps and atomic handoffs.
class StateMailbox {
  public:
    ~StateMailbox() {
        collect();
        delete pending_.exchange(nullptr);
    }
    StateMailbox() = default;
    StateMailbox(const StateMailbox &) = delete;
    StateMailbox &operator=(const StateMailbox &) = delete;
    static_assert(std::atomic<StageCommand *>::is_always_lock_free);

    void collect() noexcept {
        if (!retired_.load(std::memory_order_acquire)) {
            return;
        }
        delete retired_.exchange(nullptr, std::memory_order_acq_rel);
    }
    void publish(std::unique_ptr<StageCommand> candidate) noexcept {
        collect();
        std::unique_ptr<StageCommand> older(pending_.exchange(nullptr, std::memory_order_acq_rel));
        if (older)
            finetune::native::mergeUnconsumedOlderStages(candidate->stages, older->stages);
        pending_.store(candidate.release(), std::memory_order_release);
    }
    bool apply(RoutePipelineGraph *pipeline, std::uint64_t &installed,
               FTNativeLevels &fullLevels) noexcept {
        if (retired_.load(std::memory_order_acquire))
            return false;
        // Steady callbacks have no pending update: skip the read-modify-write exchange entirely.
        if (!pending_.load(std::memory_order_acquire))
            return false;
        auto *candidate = pending_.exchange(nullptr, std::memory_order_acq_rel);
        if (!candidate)
            return false;
        pipeline->swapStages(candidate->stages);
        installed = candidate->revision;
        fullLevels = candidate->fullLevels;
        retired_.store(candidate, std::memory_order_release);
        return true;
    }

  private:
    std::atomic<StageCommand *> pending_{nullptr};
    std::atomic<StageCommand *> retired_{nullptr};
};
} // namespace finetune::runtime
