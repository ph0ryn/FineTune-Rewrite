#include "AudioDSP/Dynamics.hpp"

#include <cmath>

#if defined(__aarch64__)
#include <arm_neon.h>
#endif

namespace finetune::dsp {
namespace {

template <bool CheckFinite> bool softLimitBlock(float *samples, std::size_t sampleCount) noexcept {
    std::size_t index = 0;
    bool finite = true;
    auto applyScalar = [&](std::size_t position) noexcept {
        const float limited = softLimit(samples[position]);
        samples[position] = limited;
        if constexpr (CheckFinite) {
            finite = finite && std::isfinite(limited);
        }
    };
#if defined(__aarch64__)
    // IEEE comparison is false for NaN and +/-Inf, so an all-lanes below-knee group already proves
    // finiteness and needs neither a write nor a separate maximum check.
    const float32x4_t threshold = vdupq_n_f32(limiterThreshold);
    for (; index + 16 <= sampleCount; index += 16) {
        const uint32x4_t below =
            vandq_u32(vandq_u32(vcleq_f32(vabsq_f32(vld1q_f32(samples + index)), threshold),
                                vcleq_f32(vabsq_f32(vld1q_f32(samples + index + 4)), threshold)),
                      vandq_u32(vcleq_f32(vabsq_f32(vld1q_f32(samples + index + 8)), threshold),
                                vcleq_f32(vabsq_f32(vld1q_f32(samples + index + 12)), threshold)));
        if (vminvq_u32(below) == 0xFFFFFFFFU) {
            continue;
        }
        for (std::size_t lane = 0; lane < 16; ++lane) {
            applyScalar(index + lane);
        }
    }
    for (; index + 4 <= sampleCount; index += 4) {
        const float32x4_t values = vld1q_f32(samples + index);
        const uint32x4_t belowKnee = vcleq_f32(vabsq_f32(values), threshold);
        if (vminvq_u32(belowKnee) == 0xFFFFFFFFU) {
            continue;
        }
        for (std::size_t lane = 0; lane < 4; ++lane) {
            applyScalar(index + lane);
        }
    }
#endif
    for (; index < sampleCount; ++index) {
        applyScalar(index);
    }
    return finite;
}

} // namespace

float softLimit(float sample) noexcept {
    const float magnitude = std::abs(sample);
    if (magnitude <= limiterThreshold) {
        return sample;
    }
    // A C1 rational continuation of y=x at the threshold, asymptotic to the ceiling.
    // The bounded overshoot ratio avoids overflowing for the largest finite Float32.
    const float overshoot = magnitude - limiterThreshold;
    const float compressed =
        limiterThreshold + limiterHeadroom * (overshoot / (overshoot + limiterHeadroom));
    return std::copysign(compressed, sample);
}

void softLimitBuffer(float *samples, std::size_t sampleCount) noexcept {
    (void)softLimitBlock<false>(samples, sampleCount);
}

bool softLimitBufferFinite(float *samples, std::size_t sampleCount) noexcept {
    return softLimitBlock<true>(samples, sampleCount);
}
} // namespace finetune::dsp
