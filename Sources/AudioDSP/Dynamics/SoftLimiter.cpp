#include "AudioDSP/Dynamics.hpp"

#include <cmath>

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
    // Most real blocks are entirely below the knee: four lane groups are inspected per iteration so
    // that one horizontal test covers 16 samples, and the scalar knee is only consulted when a
    // lane needs compression (or is non-finite). A group that is entirely below the knee needs no
    // write at all, because the surviving value is the one already in the buffer.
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
            samples[index + lane] = softLimit(samples[index + lane]);
        }
    }
    for (; index + 4 <= sampleCount; index += 4) {
        const float32x4_t values = vld1q_f32(samples + index);
        const uint32x4_t belowKnee = vcleq_f32(vabsq_f32(values), threshold);
        if (vminvq_u32(belowKnee) == 0xFFFFFFFFU) {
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
    // IEEE comparison is false for NaN and +/-Inf, so an all-lanes below-knee group already proves
    // finiteness. The validity answer therefore only has to be recomputed on the scalar fallback
    // path; below-knee groups need neither a write nor a separate maximum check. Four lane groups
    // per iteration pay one horizontal test for 16 samples.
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
            const float limited = softLimit(samples[index + lane]);
            samples[index + lane] = limited;
            finite = finite && std::isfinite(limited);
        }
    }
    for (; index + 4 <= sampleCount; index += 4) {
        const float32x4_t values = vld1q_f32(samples + index);
        const uint32x4_t belowKnee = vcleq_f32(vabsq_f32(values), threshold);
        if (vminvq_u32(belowKnee) == 0xFFFFFFFFU) {
            continue;
        }
        for (std::size_t lane = 0; lane < 4; ++lane) {
            const float limited = softLimit(samples[index + lane]);
            samples[index + lane] = limited;
            finite = finite && std::isfinite(limited);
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
