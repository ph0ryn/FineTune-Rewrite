#pragma once

#include "AudioDSP.hpp"
#include <cstdint>

namespace finetune::dsp {

struct InputBuffer {
    const float *data;
    std::uint32_t frames;
    std::uint32_t channels;
};
struct OutputBuffer {
    float *data;
    std::uint32_t frames;
    std::uint32_t channels;
};
struct RouteParameters {
    float targetGain = 1;
    float rampCoefficient = 1;
    std::uint32_t preferredLeft = 0;
    std::uint32_t preferredRight = 1;
};

// A route is one execution path. No shared gain or filter history and no synchronization
// inside this class. Construction/configuration/destruction require a quiescent owner.
class RoutePipeline {
  public:
    explicit RoutePipeline(float initialGain) noexcept : currentGain_(initialGain) {}
    RoutePipeline(const RoutePipeline &) = delete;
    RoutePipeline &operator=(const RoutePipeline &) = delete;
    float currentGain() const noexcept { return static_cast<float>(currentGain_); }
    void setGain(float gain) noexcept { currentGain_ = gain; }
    Status mapAndGain(InputBuffer input, OutputBuffer output, RouteParameters parameters) noexcept;

  private:
    // At audio sample rates, ramp steps fall below float precision before the gain settles.
    double currentGain_;
};

} // namespace finetune::dsp
