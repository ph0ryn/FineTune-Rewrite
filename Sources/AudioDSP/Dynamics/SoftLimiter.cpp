#include "AudioDSP/Dynamics.hpp"

#include <cmath>
#include <limits>

#if defined(__aarch64__)
#include <arm_neon.h>
#endif

namespace finetune::dsp {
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
    std::size_t index = 0;
#if defined(__aarch64__)
    // Most real blocks are entirely below the knee: copy four lanes at a time and only fall
    // back to the scalar knee when a lane needs compression (or carries a non-finite value).
    const float32x4_t threshold = vdupq_n_f32(limiterThreshold);
    for (; index + 4 <= sampleCount; index += 4) {
        const float32x4_t values = vld1q_f32(samples + index);
        const uint32x4_t belowKnee = vcleq_f32(vabsq_f32(values), threshold);
        if (vminvq_u32(belowKnee) == 0xFFFFFFFFU) {
            vst1q_f32(samples + index, values);
            continue;
        }
        for (std::size_t lane = 0; lane < 4; ++lane) {
            samples[index + lane] = softLimit(samples[index + lane]);
        }
    }
#endif
    for (; index < sampleCount; ++index) {
        samples[index] = softLimit(samples[index]);
    }
}

bool softLimitBufferFinite(float *samples, std::size_t sampleCount) noexcept {
    std::size_t index = 0;
    bool finite = true;
#if defined(__aarch64__)
    // A finite input always produces a finite limited sample and a non-finite input always
    // propagates, so the same vector pass can also answer the signal-validity question.
    const float32x4_t threshold = vdupq_n_f32(limiterThreshold);
    const float32x4_t maximum = vdupq_n_f32(std::numeric_limits<float>::max());
    for (; index + 4 <= sampleCount; index += 4) {
        const float32x4_t values = vld1q_f32(samples + index);
        const float32x4_t magnitudes = vabsq_f32(values);
        finite = finite && vminvq_u32(vcleq_f32(magnitudes, maximum)) == 0xFFFFFFFFU;
        const uint32x4_t belowKnee = vcleq_f32(magnitudes, threshold);
        if (vminvq_u32(belowKnee) == 0xFFFFFFFFU) {
            vst1q_f32(samples + index, values);
            continue;
        }
        for (std::size_t lane = 0; lane < 4; ++lane) {
            samples[index + lane] = softLimit(samples[index + lane]);
        }
    }
#endif
    for (; index < sampleCount; ++index) {
        const float limited = softLimit(samples[index]);
        samples[index] = limited;
        finite = finite && std::isfinite(limited);
    }
    return finite;
}
} // namespace finetune::dsp
