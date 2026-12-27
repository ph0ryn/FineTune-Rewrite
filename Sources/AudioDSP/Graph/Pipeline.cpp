#include "AudioDSP/Pipeline.hpp"
#include "../FiniteBlock.hpp"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <limits>

#if defined(__aarch64__)
#include <arm_neon.h>
#endif

namespace finetune::dsp {
namespace {
bool overlaps(InputBuffer input, OutputBuffer output) noexcept {
    if (!input.data || !output.data || input.frames == 0 || output.frames == 0) {
        return false;
    }
    const auto source = reinterpret_cast<std::uintptr_t>(input.data);
    const auto destination = reinterpret_cast<std::uintptr_t>(output.data);
    const auto sourceBytes =
        static_cast<std::uint64_t>(input.frames) * input.channels * sizeof(float);
    const auto destinationBytes =
        static_cast<std::uint64_t>(output.frames) * output.channels * sizeof(float);
    if (sourceBytes > std::numeric_limits<std::uintptr_t>::max() - source ||
        destinationBytes > std::numeric_limits<std::uintptr_t>::max() - destination) {
        return true;
    }
    if (source == destination && input.channels == output.channels) {
        return false;
    }
    return source < destination + destinationBytes && destination < source + sourceBytes;
}
void silence(OutputBuffer output) noexcept {
    if (output.frames != 0) {
        std::fill_n(output.data, static_cast<std::size_t>(output.frames) * output.channels, 0.0F);
    }
}
bool validParameters(RouteParameters p) noexcept {
    return std::isfinite(p.targetGain) && p.targetGain >= 0 && std::isfinite(p.rampCoefficient) &&
           p.rampCoefficient >= 0 && p.rampCoefficient <= 1;
}

// A steady-state gain within one ulp-scale distance of the target is snapped to it, which ends
// the exponential tail exactly instead of decaying forever in sub-float steps. Nothing depends
// on subnormal ramp steps: the observable contract is click-free per-frame smoothing.
constexpr float steadyGainEpsilon = 1.0e-7F;

void multiplyBlock(const float *source, float *destination, std::size_t count,
                   float gain) noexcept {
#if defined(__aarch64__)
    const float32x4_t factor = vdupq_n_f32(gain);
    std::size_t index = 0;
    for (; index + 4 <= count; index += 4) {
        vst1q_f32(destination + index, vmulq_f32(vld1q_f32(source + index), factor));
    }
    for (; index < count; ++index) {
        destination[index] = source[index] * gain;
    }
#else
    for (std::size_t index = 0; index < count; ++index) {
        destination[index] = source[index] * gain;
    }
#endif
}
} // namespace

Status RoutePipeline::mapAndGain(InputBuffer input, OutputBuffer output,
                                 RouteParameters p) noexcept {
    if (input.channels == 0 || input.channels > maxChannels || output.channels == 0 ||
        output.channels > maxChannels || (input.frames != 0 && !input.data) ||
        (output.frames != 0 && !output.data) || !validParameters(p) || overlaps(input, output)) {
        return Status::invalidArgument;
    }
    const auto frames = std::min(input.frames, output.frames);
    if (frames == 0) {
        silence(output);
        return Status::ok;
    }
    if (!detail::allFinite(input.data, static_cast<std::size_t>(frames) * input.channels)) {
        silence(output);
        return Status::nonFiniteSignal;
    }
    const auto left = std::min(p.preferredLeft, output.channels - 1);
    const auto right = std::min(p.preferredRight, output.channels - 1);
    const auto written = static_cast<std::size_t>(frames) * output.channels;
    // A zero coefficient holds the current gain, even within snapping distance.
    const bool held = p.rampCoefficient == 0.0F;
    const bool steady = held || std::abs(p.targetGain - currentGain_) < steadyGainEpsilon;
    if (steady && !held) {
        currentGain_ = p.targetGain;
    }
    const float blockGain = currentGain();
    // Factor gain += (target - gain) * coefficient into one multiply-add per frame.
    const double retained = 1.0 - p.rampCoefficient;
    const double targetContribution = static_cast<double>(p.targetGain) * p.rampCoefficient;
    const auto advanceGain = [&]() noexcept {
        if (steady) {
            return blockGain;
        }
        currentGain_ = currentGain_ * retained + targetContribution;
        // Converge at the same sample even when the host splits the ramp across callbacks.
        if (std::abs(p.targetGain - currentGain_) < steadyGainEpsilon) {
            currentGain_ = p.targetGain;
        }
        return currentGain();
    };
    if (input.channels == output.channels && steady) {
        // Steady-state fast path: one constant gain for the whole block, vectorized.
        if (blockGain == 1.0F) {
            if (input.data != output.data) {
                std::copy_n(input.data, written, output.data);
            }
        } else {
            multiplyBlock(input.data, output.data, written, blockGain);
        }
    } else if (input.channels == output.channels) {
        for (std::size_t frame = 0; frame < frames; ++frame) {
            // An exponential, per-frame ramp. Initial gain is supplied before activation;
            // there is no implicit gain=1 first buffer or extra startup gate here.
            const float gain = advanceGain();
            const float *source = input.data + frame * input.channels;
            float *destination = output.data + frame * output.channels;
            for (std::size_t channel = 0; channel < output.channels; ++channel) {
                destination[channel] = source[channel] * gain;
            }
        }
    } else if ((input.channels == 2 && output.channels > 2) || input.channels == 1) {
        // Channel-layout branching is hoisted out of the frame loop for the upmix paths too.
        for (std::size_t frame = 0; frame < frames; ++frame) {
            const float gain = advanceGain();
            const float *source = input.data + frame * input.channels;
            float *destination = output.data + frame * output.channels;
            const float first = source[0] * gain;
            const float second = source[input.channels == 1 ? 0 : 1] * gain;
            std::fill_n(destination, output.channels, 0.0F);
            destination[left] = first;
            destination[right] = second;
        }
    } else {
        const auto copied = std::min(input.channels, output.channels);
        for (std::size_t frame = 0; frame < frames; ++frame) {
            const float gain = advanceGain();
            const float *source = input.data + frame * input.channels;
            float *destination = output.data + frame * output.channels;
            for (std::size_t channel = 0; channel < copied; ++channel) {
                destination[channel] = source[channel] * gain;
            }
            std::fill(destination + copied, destination + output.channels, 0.0F);
        }
    }
    const auto capacity = static_cast<std::size_t>(output.frames) * output.channels;
    std::fill(output.data + written, output.data + capacity, 0.0F);
    return Status::ok;
}

} // namespace finetune::dsp
