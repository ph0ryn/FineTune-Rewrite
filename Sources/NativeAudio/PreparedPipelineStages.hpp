#pragma once

#include "AudioDSP/AudioDSP.hpp"
#include "AudioDSP/Dynamics.hpp"
#include "AudioDSP/Pipeline.hpp"
#include <algorithm>
#include <cstdint>
#include <limits>
#include <memory>

namespace finetune::native {

// Private native ownership packet. Construction, merge and destruction are non-RT.
// A changed bit with a null owner explicitly removes that stage. No bit means no change.
struct PreparedPipelineStages {
    static constexpr std::uint32_t eqChanged = 1u << 0;
    static constexpr std::uint32_t autoEQChanged = 1u << 1;
    static constexpr std::uint32_t equalizerChanged = 1u << 2;
    static constexpr std::uint32_t compensatorChanged = 1u << 3;
    static constexpr std::uint32_t allChanged = 0xF;

    std::uint32_t changedMask = 0;
    std::unique_ptr<dsp::BiquadProcessor> eq;
    std::unique_ptr<dsp::BiquadProcessor> autoEQ;
    std::unique_ptr<dsp::LoudnessEqualizer> equalizer;
    std::unique_ptr<dsp::LoudnessCompensator> compensator;
};

// Direct C++ DSP graph owned by one execution route. No C-ABI round-trip in the RT callback.
class RoutePipelineGraph {
  public:
    explicit RoutePipelineGraph(float initialGain) noexcept : mapping_(initialGain) {}
    RoutePipelineGraph(const RoutePipelineGraph &) = delete;
    RoutePipelineGraph &operator=(const RoutePipelineGraph &) = delete;

    float currentGain() const noexcept { return mapping_.currentGain(); }
    void setGain(float gain) noexcept { mapping_.setGain(gain); }

    void swapStages(PreparedPipelineStages &stages) noexcept {
        if (stages.changedMask & PreparedPipelineStages::eqChanged) {
            eq_.swap(stages.eq);
        }
        if (stages.changedMask & PreparedPipelineStages::autoEQChanged) {
            autoEQ_.swap(stages.autoEQ);
        }
        if (stages.changedMask & PreparedPipelineStages::equalizerChanged) {
            equalizer_.swap(stages.equalizer);
        }
        if (stages.changedMask & PreparedPipelineStages::compensatorChanged) {
            compensator_.swap(stages.compensator);
        }
    }

    dsp::Status process(dsp::InputBuffer input, dsp::OutputBuffer output,
                        dsp::RouteParameters parameters) noexcept {
        const auto status = mapping_.mapAndGain(input, output, parameters);
        if (status != dsp::Status::ok) {
            return status;
        }
        const auto frames = std::min(input.frames, output.frames);
        if (frames == 0) {
            return dsp::Status::ok;
        }
        auto mute = [&]() noexcept {
            std::fill_n(output.data, static_cast<std::size_t>(output.frames) * output.channels,
                        0.0F);
            return dsp::Status::nonFiniteSignal;
        };
        if (input.channels == 2 && output.channels == 2) {
            for (auto *stage : {eq_.get(), autoEQ_.get()}) {
                if (stage && stage->processInterleaved(output.data, output.data, frames, 2) !=
                                 dsp::Status::ok) {
                    return mute();
                }
            }
            if (equalizer_ &&
                equalizer_->process(output.data, output.data, frames, 2) != dsp::Status::ok) {
                return mute();
            }
            if (compensator_ &&
                compensator_->process(output.data, output.data, frames) != dsp::Status::ok) {
                return mute();
            }
        }
        for (std::size_t offset = 0, samples = static_cast<std::size_t>(frames) * output.channels;
             offset < samples;) {
            const auto count = static_cast<std::uint32_t>(
                std::min<std::size_t>(samples - offset, std::numeric_limits<std::uint32_t>::max()));
            if (!dsp::softLimitBufferFinite(output.data + offset, count)) {
                return mute();
            }
            offset += count;
        }
        return dsp::Status::ok;
    }

  private:
    dsp::RoutePipeline mapping_;
    std::unique_ptr<dsp::BiquadProcessor> eq_;
    std::unique_ptr<dsp::BiquadProcessor> autoEQ_;
    std::unique_ptr<dsp::LoudnessEqualizer> equalizer_;
    std::unique_ptr<dsp::LoudnessCompensator> compensator_;
};

// Exclusive NRT-only merge of distinct, unconsumed packets for the same pipeline generation.
// Newer masked values (including explicit null) win. Missing values are stolen from older.
// Both masks must be subsets of allChanged. Older is consumed (mask=0), and its superseded
// owners remain for NRT destruction. Never pass RT-retired packets or concurrently used data.
inline void mergeUnconsumedOlderStages(PreparedPipelineStages &newer,
                                       PreparedPipelineStages &older) noexcept {
    const auto inherited = older.changedMask & ~newer.changedMask;
    if (inherited & PreparedPipelineStages::eqChanged) {
        newer.eq = std::move(older.eq);
    }
    if (inherited & PreparedPipelineStages::autoEQChanged) {
        newer.autoEQ = std::move(older.autoEQ);
    }
    if (inherited & PreparedPipelineStages::equalizerChanged) {
        newer.equalizer = std::move(older.equalizer);
    }
    if (inherited & PreparedPipelineStages::compensatorChanged) {
        newer.compensator = std::move(older.compensator);
    }
    newer.changedMask |= older.changedMask;
    older.changedMask = 0;
}

} // namespace finetune::native
