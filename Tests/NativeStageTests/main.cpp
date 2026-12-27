#include "../../Sources/NativeAudio/PreparedPipelineStages.hpp"
#include "../NativeRuntimeTests/NativeTestReport.hpp"
#include <array>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <new>

namespace observation {
std::atomic<bool> callback{false};
std::atomic<std::size_t> allocations{0}, deletions{0}, allDeletions{0};
static_assert(std::atomic<std::size_t>::is_always_lock_free);
void allocation() noexcept {
    if (callback.load(std::memory_order_relaxed))
        ++allocations;
}
void deletion(void *p) noexcept {
    if (p) {
        ++allDeletions;
        if (callback.load(std::memory_order_relaxed))
            ++deletions;
    }
}
} // namespace observation
void *operator new(std::size_t size) {
    observation::allocation();
    if (void *p = std::malloc(size ? size : 1))
        return p;
    std::abort();
}
void *operator new[](std::size_t size) { return ::operator new(size); }
void operator delete(void *p) noexcept {
    observation::deletion(p);
    std::free(p);
}
void operator delete[](void *p) noexcept { ::operator delete(p); }
void operator delete(void *p, std::size_t) noexcept { ::operator delete(p); }
void operator delete[](void *p, std::size_t) noexcept { ::operator delete(p); }
void *operator new(std::size_t size, std::align_val_t alignment) {
    observation::allocation();
    void *p = nullptr;
    if (posix_memalign(&p, static_cast<std::size_t>(alignment), size ? size : 1) != 0)
        std::abort();
    return p;
}
void *operator new[](std::size_t size, std::align_val_t a) { return ::operator new(size, a); }
void operator delete(void *p, std::align_val_t) noexcept { ::operator delete(p); }
void operator delete[](void *p, std::align_val_t) noexcept { ::operator delete(p); }
void operator delete(void *p, std::size_t, std::align_val_t) noexcept { ::operator delete(p); }
void operator delete[](void *p, std::size_t, std::align_val_t) noexcept { ::operator delete(p); }

namespace {
namespace dsp = finetune::dsp;
using finetune::native::mergeUnconsumedOlderStages;
using finetune::native::PreparedPipelineStages;
using finetune::native::RoutePipelineGraph;
using Stages = PreparedPipelineStages;
using Buffer = std::array<float, 4096>;
constexpr std::array<std::uint32_t, 4> bits{Stages::eqChanged, Stages::autoEQChanged,
                                            Stages::equalizerChanged, Stages::compensatorChanged};
std::size_t failures = 0, assertions = 0, inputs = 1;
const char *currentID = "startup";
const char *firstFailure = nullptr;
bool check(bool value, const char *property) {
    ++assertions;
    if (!value) {
        if (!firstFailure)
            firstFailure = property;
        if (failures < 12)
            std::fprintf(stderr, "%s: %s\n", currentID, property);
        ++failures;
        return false;
    }
    return true;
}
#define CHECK(expr) check(bool(expr), #expr)

std::unique_ptr<RoutePipelineGraph> pipeline(float gain = 1) {
    auto p = std::make_unique<RoutePipelineGraph>(gain);
    CHECK(p != nullptr);
    return p;
}

std::unique_ptr<dsp::BiquadProcessor> makeBiquad(bool newer) {
    const std::array<double, 5> coefficients{newer ? 0.5 : 0.25, 0, 0, newer ? -0.25 : -0.75, 0};
    dsp::PreparedBiquad prepared;
    CHECK(dsp::prepareBiquad(coefficients, 2, prepared) == dsp::Status::ok);
    auto p = std::make_unique<dsp::BiquadProcessor>();
    CHECK(p->configure(prepared) == dsp::Status::ok);
    return p;
}

std::unique_ptr<dsp::LoudnessEqualizer> makeEqualizer() {
    const dsp::LoudnessSettings s{-12, 4, 6, 4, 1.5F, 6, 30, 15, 10, 100, 3, 70, -80, 4, true};
    auto eq = std::make_unique<dsp::LoudnessEqualizer>(s, 48000);
    CHECK(eq->isValid());
    return eq;
}

std::unique_ptr<dsp::LoudnessCompensator> makeCompensator(bool newer) {
    auto comp = std::make_unique<dsp::LoudnessCompensator>(48000);
    CHECK(comp->updateVolume(newer ? 0.65F : 0.4F) == dsp::Status::ok);
    return comp;
}

Stages packet(std::uint32_t mask, std::uint32_t present, bool newer = false) {
    Stages result;
    result.changedMask = mask;
    if (mask & present & Stages::eqChanged)
        result.eq = makeBiquad(newer);
    if (mask & present & Stages::autoEQChanged)
        result.autoEQ = makeBiquad(newer);
    if (mask & present & Stages::equalizerChanged)
        result.equalizer = makeEqualizer();
    if (mask & present & Stages::compensatorChanged)
        result.compensator = makeCompensator(newer);
    return result;
}
std::array<void *, 4> identities(const Stages &s) {
    return {s.eq.get(), s.autoEQ.get(), s.equalizer.get(), s.compensator.get()};
}
Buffer input(bool second = false) {
    Buffer b{};
    for (std::size_t i = 0; i < b.size(); i += 2) {
        b[i] = second ? 0.003F : 0.01F;
        b[i + 1] = second ? -0.002F : -0.005F;
    }
    return b;
}
Buffer process(RoutePipelineGraph *p, const Buffer &in, dsp::RouteParameters parameters) {
    Buffer out{};
    CHECK(p->process({in.data(), 2048, 2}, {out.data(), 2048, 2}, parameters) == dsp::Status::ok);
    return out;
}
void swapObserved(RoutePipelineGraph *p, Stages &stages) {
    const auto a = observation::allocations.load(), d = observation::deletions.load();
    observation::callback = true;
    p->swapStages(stages);
    observation::callback = false;
    CHECK(observation::allocations == a);
    CHECK(observation::deletions == d);
}
Buffer callback(RoutePipelineGraph *p, const Buffer &in, dsp::RouteParameters parameters,
                Stages *update = nullptr) {
    const auto a = observation::allocations.load(), d = observation::deletions.load();
    observation::callback = true;
    if (update)
        p->swapStages(*update);
    auto out = process(p, in, parameters);
    observation::callback = false;
    CHECK(observation::allocations == a);
    CHECK(observation::deletions == d);
    return out;
}
void install(RoutePipelineGraph *p) {
    auto stages = packet(Stages::allChanged, Stages::allChanged);
    swapObserved(p, stages);
    CHECK(identities(stages) == (std::array<void *, 4>{}));
}
void fourStageSwapClearAndRetire() {
    auto p = pipeline(), reference = pipeline();
    auto prepared = packet(Stages::allChanged, Stages::allChanged);
    const auto installed = identities(prepared);
    swapObserved(p.get(), prepared);
    CHECK(identities(prepared) == (std::array<void *, 4>{}));
    CHECK(prepared.changedMask == Stages::allChanged);
    install(reference.get());
    const dsp::RouteParameters parameters{};
    const auto first = input();
    CHECK(callback(p.get(), first, parameters) == process(reference.get(), first, parameters));
    Stages retired;
    retired.changedMask = Stages::allChanged;
    const auto gain = p->currentGain();
    swapObserved(p.get(), retired);
    CHECK(identities(retired) == installed);
    CHECK(retired.changedMask == Stages::allChanged);
    CHECK(p->currentGain() == gain);
    const auto next = input(true);
    auto expected = process(reference.get(), next, parameters);
    // Quiescent unit-only borrow of returned handles observes all four histories.
    // No retired packet is merged or republished into a runtime/pipeline.
    Buffer observed = next;
    CHECK(retired.eq->processInterleaved(observed.data(), observed.data(), 2048, 2) ==
          dsp::Status::ok);
    CHECK(retired.autoEQ->processInterleaved(observed.data(), observed.data(), 2048, 2) ==
          dsp::Status::ok);
    CHECK(retired.equalizer->process(observed.data(), observed.data(), 2048, 2) == dsp::Status::ok);
    CHECK(retired.compensator->process(observed.data(), observed.data(), 2048) == dsp::Status::ok);
    dsp::softLimitBuffer(observed.data(), observed.size());
    CHECK(observed == expected);
    CHECK(callback(p.get(), next, parameters) == next);
    const auto deleted = observation::allDeletions.load();
    retired.eq.reset();
    retired.autoEQ.reset();
    retired.equalizer.reset();
    retired.compensator.reset();
    CHECK(observation::allDeletions >= deleted + 4);
}
void unmaskedGainAndHistory() {
    auto p = pipeline(0.25F), reference = pipeline(0.25F);
    install(p.get());
    install(reference.get());
    dsp::RouteParameters parameters{};
    parameters.targetGain = 0.8F;
    parameters.rampCoefficient = 0.02F;
    const auto warm = input();
    CHECK(callback(p.get(), warm, parameters) == process(reference.get(), warm, parameters));
    const auto gain = p->currentGain();
    Stages unchanged;
    const auto next = input(true);
    CHECK(callback(p.get(), next, parameters, &unchanged) ==
          process(reference.get(), next, parameters));
    CHECK(p->currentGain() == reference->currentGain());
    CHECK(gain != 0.25F);
    CHECK(identities(unchanged) == (std::array<void *, 4>{}));
}
void singleStagePreservesOthers() {
    inputs = 8;
    for (auto bit : bits)
        for (bool present : {false, true}) {
            auto p = pipeline(0.4F), reference = pipeline(0.4F);
            install(p.get());
            install(reference.get());
            dsp::RouteParameters parameters{};
            parameters.targetGain = 0.9F;
            parameters.rampCoefficient = 0.01F;
            const auto warm = input();
            CHECK(callback(p.get(), warm, parameters) ==
                  process(reference.get(), warm, parameters));
            auto change = packet(bit, present ? bit : 0, true);
            auto refChange = packet(bit, present ? bit : 0, true);
            reference->swapStages(refChange);
            const auto gain = p->currentGain();
            swapObserved(p.get(), change);
            CHECK(p->currentGain() == gain);
            CHECK(callback(p.get(), input(true), parameters) ==
                  process(reference.get(), input(true), parameters));
        }
}
void mergePendingTwoAndNewThree() {
    auto older = packet(Stages::eqChanged | Stages::equalizerChanged, Stages::allChanged);
    auto newer =
        packet(Stages::autoEQChanged | Stages::equalizerChanged | Stages::compensatorChanged,
               Stages::autoEQChanged | Stages::compensatorChanged, true);
    const auto oldIDs = identities(older), newIDs = identities(newer);
    mergeUnconsumedOlderStages(newer, older);
    CHECK(newer.changedMask == Stages::allChanged);
    CHECK(older.changedMask == 0);
    CHECK(newer.eq.get() == oldIDs[0]);
    CHECK(newer.autoEQ.get() == newIDs[1]);
    CHECK(newer.equalizer == nullptr);
    CHECK(newer.compensator.get() == newIDs[3]);
    CHECK(older.eq == nullptr && older.equalizer.get() == oldIDs[2]);
    auto p = pipeline(), reference = pipeline();
    Stages refStages;
    refStages.changedMask = Stages::eqChanged | Stages::autoEQChanged | Stages::compensatorChanged;
    refStages.eq = makeBiquad(false);
    refStages.autoEQ = makeBiquad(true);
    refStages.compensator = makeCompensator(true);
    reference->swapStages(refStages);
    swapObserved(p.get(), newer);
    CHECK(callback(p.get(), input(), dsp::RouteParameters{}) ==
          process(reference.get(), input(), dsp::RouteParameters{}));
}
std::array<std::uint32_t, 2> ternaryState(unsigned value) {
    std::uint32_t mask = 0, present = 0;
    for (auto bit : bits) {
        const auto digit = value % 3;
        if (digit)
            mask |= bit;
        if (digit == 2)
            present |= bit;
        value /= 3;
    }
    return {mask, present};
}
void exhaustiveUnconsumedMerge() {
    inputs = 81 * 81;
    std::size_t pairs = 0;
    for (unsigned n = 0; n < 81; ++n)
        for (unsigned o = 0; o < 81; ++o) {
            const auto ns = ternaryState(n), os = ternaryState(o);
            auto newer = packet(ns[0], ns[1], true), older = packet(os[0], os[1]);
            const auto newIDs = identities(newer), oldIDs = identities(older);
            mergeUnconsumedOlderStages(newer, older);
            CHECK(newer.changedMask == (ns[0] | os[0]));
            CHECK(older.changedMask == 0);
            const auto got = identities(newer), left = identities(older);
            for (std::size_t i = 0; i < bits.size(); ++i) {
                CHECK(got[i] == ((ns[0] & bits[i]) ? newIDs[i] : oldIDs[i]));
                CHECK(left[i] == ((ns[0] & bits[i]) ? oldIDs[i] : nullptr));
            }
            ++pairs;
        }
    CHECK(pairs == 6561);
}
struct Result {
    const char *id;
    void (*run)();
};
std::array<Result, 5> results{{
    {"Tests/NativeStageTests/main.cpp::fourStageSwapClearAndRetire", fourStageSwapClearAndRetire},
    {"Tests/NativeStageTests/main.cpp::unmaskedGainAndHistory", unmaskedGainAndHistory},
    {"Tests/NativeStageTests/main.cpp::singleStagePreservesOthers", singleStagePreservesOthers},
    {"Tests/NativeStageTests/main.cpp::mergePendingTwoAndNewThree", mergePendingTwoAndNewThree},
    {"Tests/NativeStageTests/main.cpp::exhaustiveUnconsumedMerge", exhaustiveUnconsumedMerge},
}};
} // namespace
int main(int argc, char **argv) {
    const char *reportPath = nullptr;
    bool inject = false;
    for (int i = 1; i < argc; ++i) {
        if (std::strcmp(argv[i], "--inject-check-failure") == 0) {
            inject = true;
        } else if (std::strcmp(argv[i], "--report") == 0 && i + 1 < argc &&
                   argv[i + 1][0] != '\0') {
            reportPath = argv[++i];
        } else {
            std::fputs("Usage: NativeStageTests [--report path.json] [--inject-check-failure]\n",
                       stderr);
            return 2;
        }
    }
    finetune::test::NativeTestReport report;
    if (reportPath && !report.begin(reportPath))
        return 2;
    std::array<finetune::test::NativeTestResult, results.size()> reported{};
    for (std::size_t i = 0; i < results.size(); ++i) {
        const auto &r = results[i];
        currentID = r.id;
        firstFailure = nullptr;
        const auto beforeFailures = failures, beforeAssertions = assertions;
        inputs = 1;
        if (inject && i == 0)
            CHECK(false);
        const auto beforeCaseAssertions = assertions;
        r.run();
        CHECK(assertions > beforeCaseAssertions);
        CHECK(inputs > 0);
        reported[i] = {r.id,
                       1,
                       inputs,
                       assertions - beforeAssertions,
                       static_cast<std::size_t>(failures - beforeFailures),
                       firstFailure};
        std::printf("%s: %s (%zu inputs, %zu always-on assertions)\n", r.id,
                    reported[i].failures ? "FAIL" : "PASS", reported[i].inputs,
                    reported[i].assertions);
    }
    char extra[256];
    std::snprintf(extra, sizeof extra,
                  "\"callback_allocations\":%zu,\"callback_deletions\":%zu,"
                  "\"total_deletions\":%zu",
                  observation::allocations.load(), observation::deletions.load(),
                  observation::allDeletions.load());
    const bool reportedAll = report.finish(reported, extra);
    return failures == 0 && reportedAll ? 0 : 1;
}
