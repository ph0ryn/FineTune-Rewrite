#pragma once

#include <cmath>
#include <cstddef>
#include <limits>

#if defined(__aarch64__)
#include <arm_neon.h>
#endif

namespace finetune::dsp::detail {
// Exact IEEE finite predicate for a whole block. NaN and +/-Inf fail the unsigned magnitude
// comparison, so an all-true lane mask proves finiteness without touching the scalar unit for the
// common case. Scalar tails and non-ARM64 targets keep the portable definition.
inline bool allFinite(const float *samples, std::size_t count) noexcept {
#if defined(__aarch64__)
    const float32x4_t maximum = vdupq_n_f32(std::numeric_limits<float>::max());
    uint32x4_t finite = vdupq_n_u32(0xFFFFFFFFU);
    std::size_t index = 0;
    for (; index + 4 <= count; index += 4) {
        finite = vandq_u32(finite, vcleq_f32(vabsq_f32(vld1q_f32(samples + index)), maximum));
    }
    if (vminvq_u32(finite) != 0xFFFFFFFFU) {
        return false;
    }
#else
    std::size_t index = 0;
#endif
    for (; index < count; ++index) {
        if (!std::isfinite(samples[index])) {
            return false;
        }
    }
    return true;
}
} // namespace finetune::dsp::detail
