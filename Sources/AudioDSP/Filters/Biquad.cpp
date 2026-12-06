#include "../FiniteBlock.hpp"
#include "AudioDSP/AudioDSP.hpp"

#include <algorithm>
#include <cmath>
#include <limits>
#include <numbers>

#if defined(__aarch64__)
#include <arm_neon.h>
#endif

namespace finetune::dsp {
namespace {
constexpr BiquadCoefficients unity{1, 0, 0, 0, 0};

bool validFilter(FilterSpec filter) noexcept {
    return (filter.type == FilterType::peaking || filter.type == FilterType::lowShelf ||
            filter.type == FilterType::highShelf) &&
           std::isfinite(filter.frequency) && filter.frequency >= 0 &&
           std::isfinite(filter.gainDB) && std::isfinite(filter.q) && filter.q > 0;
}

bool stable(const BiquadCoefficients &c) noexcept {
    return std::all_of(c.begin(), c.end(), [](double x) { return std::isfinite(x); }) &&
           std::abs(c[4]) < 1 && 1 + c[3] + c[4] > 0 && 1 - c[3] + c[4] > 0;
}

// Exact identity: an RBJ section prepared at 0 dB gain divides equal numerator and denominator
// values, so a flat band is a bit-exact no-op that can be skipped without touching delays.
bool unitySection(const BiquadCoefficients &c) noexcept {
    return c[0] == 1 && c[1] == c[3] && c[2] == c[4];
}
} // namespace

BiquadCoefficients coefficients(FilterSpec filter, double sampleRate) noexcept {
    if (!validFilter(filter) || !std::isfinite(sampleRate) || sampleRate <= 0) {
        BiquadCoefficients invalid;
        invalid.fill(std::numeric_limits<double>::quiet_NaN());
        return invalid;
    }
    // Independently expressed RBJ transfer functions from W3C Audio EQ Cookbook,
    // https://www.w3.org/TR/2021/NOTE-audio-eq-cookbook-20210608/#formulae
    const double amplitude = std::pow(10.0, static_cast<double>(filter.gainDB) / 40.0);
    const double angle = 2 * std::numbers::pi * filter.frequency / sampleRate;
    const double cosine = std::cos(angle);
    const double alpha = std::sin(angle) / (2 * filter.q);
    double b0, b1, b2, a0, a1, a2;
    if (filter.type == FilterType::peaking) {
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
        if (filter.type == FilterType::lowShelf) {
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

double preWarpFrequency(double frequency, double sourceRate, double targetRate) noexcept {
    // Preserve the analogue frequency under inverse/forward bilinear substitution.
    return targetRate / std::numbers::pi *
           std::atan(sourceRate / targetRate * std::tan(std::numbers::pi * frequency / sourceRate));
}

GraphicEQCoefficients graphicEQCoefficients(std::span<const float> gains,
                                            double sampleRate) noexcept {
    GraphicEQCoefficients result{};
    for (std::size_t section = 0; section < graphicEQFrequencies.size(); ++section) {
        const auto c = gains.size() != graphicEQFrequencies.size() ||
                               graphicEQFrequencies[section] >= sampleRate / 2
                           ? unity
                           : coefficients({FilterType::peaking, graphicEQFrequencies[section],
                                           gains[section], graphicEQQ},
                                          sampleRate);
        std::copy(c.begin(), c.end(), result.begin() + section * 5);
    }
    return result;
}

Status autoEQCoefficients(std::span<const FilterSpec> filters, double sampleRate,
                          double profileOptimizedRate, std::span<double> output) noexcept {
    if (filters.size() > maxBiquadSections || output.size() < filters.size() * 5 ||
        !std::isfinite(sampleRate) || sampleRate <= 0 || !std::isfinite(profileOptimizedRate) ||
        profileOptimizedRate <= 0 || !std::all_of(filters.begin(), filters.end(), validFilter)) {
        return Status::invalidArgument;
    }
    std::array<double, maxBiquadSections * 5> completed{};
    for (std::size_t section = 0; section < filters.size(); ++section) {
        auto filter = filters[section];
        if (std::abs(sampleRate - profileOptimizedRate) >= 1) {
            filter.frequency = preWarpFrequency(filter.frequency, profileOptimizedRate, sampleRate);
        }
        const auto c = filter.frequency <= 0 || filter.frequency >= sampleRate / 2
                           ? unity
                           : coefficients(filter, sampleRate);
        if (!std::all_of(c.begin(), c.end(), [](double x) { return std::isfinite(x); })) {
            return Status::invalidConfiguration;
        }
        std::copy(c.begin(), c.end(), completed.begin() + section * 5);
    }
    std::copy_n(completed.begin(), filters.size() * 5, output.begin());
    return Status::ok;
}

Status prepareBiquad(std::span<const double> input, std::size_t channelCount,
                     PreparedBiquad &output) noexcept {
    if (channelCount == 0 || channelCount > maxChannels || input.size() % 5 != 0 ||
        input.size() / 5 > maxBiquadSections) {
        return Status::invalidArgument;
    }
    PreparedBiquad candidate;
    candidate.channelCount_ = channelCount;
    candidate.sectionCount_ = input.size() / 5;
    for (std::size_t section = 0; section < candidate.sectionCount_; ++section) {
        auto &c = candidate.sections_[section];
        std::copy_n(input.begin() + section * 5, 5, c.begin());
        if (!stable(c)) {
            return Status::invalidConfiguration;
        }
    }
    for (std::size_t section = 0; section < candidate.sectionCount_; ++section) {
        if (!unitySection(candidate.sections_[section])) {
            candidate.activeSections_[candidate.activeCount_++] =
                static_cast<std::uint8_t>(section);
        }
    }
    candidate.valid_ = true;
    output = candidate;
    return Status::ok;
}

Status BiquadProcessor::configure(const PreparedBiquad &prepared) noexcept {
    if (!prepared.valid_) {
        return Status::invalidConfiguration;
    }
    prepared_ = prepared;
    reset();
    return Status::ok;
}

void BiquadProcessor::reset() noexcept { delays_ = {}; }

Status BiquadProcessor::process(std::span<const ConstChannelView> input,
                                std::span<const ChannelView> output,
                                std::size_t frameCount) noexcept {
    if (frameCount == 0) {
        return Status::ok;
    }
    if (!prepared_.valid_ || input.size() != prepared_.channelCount_ ||
        output.size() != input.size()) {
        return Status::invalidArgument;
    }
    for (std::size_t channel = 0; channel < input.size(); ++channel) {
        if (!input[channel].data || !output[channel].data || input[channel].stride == 0 ||
            output[channel].stride == 0 ||
            frameCount - 1 > std::numeric_limits<std::size_t>::max() / input[channel].stride ||
            frameCount - 1 > std::numeric_limits<std::size_t>::max() / output[channel].stride) {
            return Status::invalidArgument;
        }
    }
    const auto failSignal = [&]() noexcept {
        for (const auto &channel : output) {
            for (std::size_t frame = 0; frame < frameCount; ++frame) {
                channel.data[frame * channel.stride] = 0;
            }
        }
        reset();
        return Status::nonFiniteSignal;
    };
    // Validate the whole input block first. A non-finite sample still mutes every frame and
    // resets history, but no partially advanced delay state can survive the failure.
    for (std::size_t channel = 0; channel < input.size(); ++channel) {
        const auto &source = input[channel];
        for (std::size_t frame = 0; frame < frameCount; ++frame) {
            if (!std::isfinite(source.data[frame * source.stride])) {
                return failSignal();
            }
        }
    }
    // Disabled processing and an all-flat configuration are bit-exact bypasses that keep the
    // delay history frozen; avoid touching the filter state and skip an aliased copy.
    if (!enabled_ || prepared_.activeCount_ == 0) {
        for (std::size_t channel = 0; channel < input.size(); ++channel) {
            const auto &source = input[channel];
            const auto &destination = output[channel];
            if (source.data == destination.data && source.stride == destination.stride) {
                continue;
            }
            for (std::size_t frame = 0; frame < frameCount; ++frame) {
                destination.data[frame * destination.stride] = source.data[frame * source.stride];
            }
        }
        return Status::ok;
    }
    // Frame-outer iteration lets the processor overlap the independent per-section recursions
    // across neighbouring frames; a section-outer loop was measured ~2x slower for active bands
    // because it leaves only one serial dependency chain in flight at a time.
    for (std::size_t channel = 0; channel < input.size(); ++channel) {
        const auto &source = input[channel];
        const auto &destination = output[channel];
        for (std::size_t frame = 0; frame < frameCount; ++frame) {
            double sample = source.data[frame * source.stride];
            for (std::size_t active = 0; active < prepared_.activeCount_; ++active) {
                const auto section = prepared_.activeSections_[active];
                const auto &c = prepared_.sections_[section];
                auto &delay = delays_[channel][section];
                // Transposed direct form II: two double accumulators per channel/section.
                const double filtered = c[0] * sample + delay.z1;
                delay.z1 = c[1] * sample - c[3] * filtered + delay.z2;
                delay.z2 = c[2] * sample - c[4] * filtered;
                sample = filtered;
            }
            const float result = static_cast<float>(sample);
            if (!std::isfinite(result)) {
                return failSignal();
            }
            destination.data[frame * destination.stride] = result;
        }
    }
    return Status::ok;
}

Status BiquadProcessor::processStereo(const float *input, float *output,
                                      std::size_t frameCount) noexcept {
    const auto sampleCount = frameCount * 2;
#if defined(__aarch64__)
    if (!detail::allFinite(input, sampleCount)) {
        std::fill_n(output, sampleCount, 0.0F);
        reset();
        return Status::nonFiniteSignal;
    }
#else
    for (std::size_t index = 0; index < sampleCount; ++index) {
        if (!std::isfinite(input[index])) {
            std::fill_n(output, sampleCount, 0.0F);
            reset();
            return Status::nonFiniteSignal;
        }
    }
#endif
    if (!enabled_ || prepared_.activeCount_ == 0) {
        if (input != output) {
            std::copy_n(input, sampleCount, output);
        }
        return Status::ok;
    }
#if defined(__aarch64__)
    // Delay state and coefficients are hoisted out of the frame loop: the packed lane pair and the
    // pre-negated/splatted coefficients are loop-invariant, so the per-frame work is five FMA-class
    // operations per active section instead of a rebuild of all five vectors. The output finiteness
    // check is fused into the same pass over `output` that stores each frame.
    const std::size_t activeCount = prepared_.activeCount_;
    std::array<std::size_t, maxBiquadSections> sections{};
    std::array<float64x2_t, maxBiquadSections> b0{}, b1{}, b2{}, a1{}, a2{}, z1{}, z2{};
    for (std::size_t active = 0; active < activeCount; ++active) {
        const auto section = prepared_.activeSections_[active];
        const auto &c = prepared_.sections_[section];
        sections[active] = section;
        b0[active] = vdupq_n_f64(c[0]);
        b1[active] = vdupq_n_f64(c[1]);
        b2[active] = vdupq_n_f64(c[2]);
        a1[active] = vnegq_f64(vdupq_n_f64(c[3]));
        a2[active] = vnegq_f64(vdupq_n_f64(c[4]));
        z1[active] = {delays_[0][section].z1, delays_[1][section].z1};
        z2[active] = {delays_[0][section].z2, delays_[1][section].z2};
    }
    uint32x2_t outputFinite = vdup_n_u32(0xFFFFFFFFU);
    const float32x2_t maximumLane = vdup_n_f32(std::numeric_limits<float>::max());
    for (std::size_t frame = 0; frame < frameCount; ++frame) {
        // Both channels share one double-precision lane pair. FMA keeps the three-tap recurrence
        // to its minimum instruction count; the fused rounding is monotone and every compatibility
        // tolerance is expressed in dB, never as a bit-exact filter result.
        float64x2_t sample = vcvt_f64_f32(vld1_f32(input + frame * 2));
        for (std::size_t active = 0; active < activeCount; ++active) {
            const auto filtered = vfmaq_f64(z1[active], b0[active], sample);
            const auto nextZ1 =
                vfmaq_f64(vfmaq_f64(z2[active], b1[active], sample), a1[active], filtered);
            z2[active] = vfmaq_f64(vmulq_f64(b2[active], sample), a2[active], filtered);
            z1[active] = nextZ1;
            sample = filtered;
        }
        const float32x2_t narrowed = vcvt_f32_f64(sample);
        outputFinite = vand_u32(outputFinite, vcge_f32(maximumLane, vabs_f32(narrowed)));
        vst1_f32(output + frame * 2, narrowed);
    }
    if ((vget_lane_u32(outputFinite, 0) & vget_lane_u32(outputFinite, 1)) != 0xFFFFFFFFU) {
        std::fill_n(output, sampleCount, 0.0F);
        reset();
        return Status::nonFiniteSignal;
    }
    for (std::size_t active = 0; active < activeCount; ++active) {
        const auto section = sections[active];
        auto &left = delays_[0][section];
        auto &right = delays_[1][section];
        left.z1 = vgetq_lane_f64(z1[active], 0);
        left.z2 = vgetq_lane_f64(z2[active], 0);
        right.z1 = vgetq_lane_f64(z1[active], 1);
        right.z2 = vgetq_lane_f64(z2[active], 1);
    }
    return Status::ok;
#else
    for (std::size_t frame = 0; frame < frameCount; ++frame) {
        double sampleLeft = input[frame * 2];
        double sampleRight = input[frame * 2 + 1];
        for (std::size_t active = 0; active < prepared_.activeCount_; ++active) {
            const auto section = prepared_.activeSections_[active];
            const auto &c = prepared_.sections_[section];
            auto &left = delays_[0][section];
            auto &right = delays_[1][section];
            const double filteredLeft = c[0] * sampleLeft + left.z1;
            left.z1 = c[1] * sampleLeft - c[3] * filteredLeft + left.z2;
            left.z2 = c[2] * sampleLeft - c[4] * filteredLeft;
            const double filteredRight = c[0] * sampleRight + right.z1;
            right.z1 = c[1] * sampleRight - c[3] * filteredRight + right.z2;
            right.z2 = c[2] * sampleRight - c[4] * filteredRight;
            sampleLeft = filteredLeft;
            sampleRight = filteredRight;
        }
        output[frame * 2] = static_cast<float>(sampleLeft);
        output[frame * 2 + 1] = static_cast<float>(sampleRight);
    }
    // One finiteness check per block preserves the fail-safe mute plus reset policy.
    for (std::size_t index = 0; index < sampleCount; ++index) {
        if (!std::isfinite(output[index])) {
            std::fill_n(output, sampleCount, 0.0F);
            reset();
            return Status::nonFiniteSignal;
        }
    }
    return Status::ok;
#endif
}

Status BiquadProcessor::processInterleaved(const float *input, float *output,
                                           std::size_t frameCount,
                                           std::size_t channelCount) noexcept {
    if (frameCount == 0) {
        return Status::ok;
    }
    if (!input || !output || channelCount == 0 || channelCount > maxChannels) {
        return Status::invalidArgument;
    }
    if (!prepared_.valid_ || channelCount != prepared_.channelCount_) {
        return Status::invalidArgument;
    }
    if (frameCount - 1 > std::numeric_limits<std::size_t>::max() / channelCount) {
        return Status::invalidArgument;
    }
    if (channelCount == 2) {
        return processStereo(input, output, frameCount);
    }
    std::array<ConstChannelView, maxChannels> inputs{};
    std::array<ChannelView, maxChannels> outputs{};
    for (std::size_t channel = 0; channel < channelCount; ++channel) {
        inputs[channel] = {input + channel, channelCount};
        outputs[channel] = {output + channel, channelCount};
    }
    return process(std::span(inputs).first(channelCount), std::span(outputs).first(channelCount),
                   frameCount);
}
} // namespace finetune::dsp
