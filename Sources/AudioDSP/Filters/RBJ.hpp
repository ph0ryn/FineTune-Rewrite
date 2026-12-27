#pragma once

#include "AudioDSP/AudioDSP.hpp"

#include <cmath>

namespace finetune::dsp::detail {

// Independently expressed RBJ transfer functions from W3C Audio EQ Cookbook,
// https://www.w3.org/TR/2021/NOTE-audio-eq-cookbook-20210608/#formulae
inline BiquadCoefficients rbjCoefficients(FilterType type, float gainDB, double cosine,
                                          double alpha) noexcept {
    const double amplitude = std::pow(10.0, static_cast<double>(gainDB) / 40.0);
    double b0, b1, b2, a0, a1, a2;
    if (type == FilterType::peaking) {
        b0 = 1 + alpha * amplitude;
        b1 = -2 * cosine;
        b2 = 1 - alpha * amplitude;
        a0 = 1 + alpha / amplitude;
        a1 = -2 * cosine;
        a2 = 1 - alpha / amplitude;
    } else {
        const double sum = amplitude + 1;
        const double difference = amplitude - 1;
        const double width = 2 * std::sqrt(amplitude) * alpha;
        if (type == FilterType::lowShelf) {
            b0 = amplitude * (sum - difference * cosine + width);
            b1 = 2 * amplitude * (difference - sum * cosine);
            b2 = amplitude * (sum - difference * cosine - width);
            a0 = sum + difference * cosine + width;
            a1 = -2 * (difference + sum * cosine);
            a2 = sum + difference * cosine - width;
        } else {
            b0 = amplitude * (sum + difference * cosine + width);
            b1 = -2 * amplitude * (difference + sum * cosine);
            b2 = amplitude * (sum + difference * cosine - width);
            a0 = sum - difference * cosine + width;
            a1 = 2 * (difference - sum * cosine);
            a2 = sum - difference * cosine - width;
        }
    }
    return {b0 / a0, b1 / a0, b2 / a0, a1 / a0, a2 / a0};
}

} // namespace finetune::dsp::detail
