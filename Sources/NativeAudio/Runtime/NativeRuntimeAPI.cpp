#include "RouteState.hpp"

using namespace finetune::runtime;

extern "C" FTNativeResult ft_native_route_prepare(const FTNativeRouteRequest *request,
                                                  FTNativeRoute **route, FTNativeError *failure) {
    return prepareWithHal(request, route, failure, systemHalAPI());
}

extern "C" FTNativeResult ft_native_route_update(FTNativeRoute *route,
                                                 const FTNativeOutputState *state,
                                                 FTNativeError *error) {
    if (!route || !state)
        return fail(failure(FT_NATIVE_FAILURE, FT_NATIVE_INPUT, invalidInput), error);
    if (error)
        *error = {};
    const auto problem = updateRoute(*route, *state);
    return problem.kind == FT_NATIVE_NO_FAILURE ? FT_NATIVE_OK : fail(problem, error);
}

extern "C" FTNativeResult ft_native_route_start_muted(FTNativeRoute *route,
                                                      const FTNativeOutputState *state,
                                                      FTNativeError *error) {
    if (!route || !state)
        return fail(failure(FT_NATIVE_FAILURE, FT_NATIVE_INPUT, invalidInput), error);
    if (error)
        *error = {};
    const auto problem = startRoute(*route, *state, false);
    if (problem.kind == FT_NATIVE_NO_FAILURE)
        return FT_NATIVE_OK;
    route->primary = problem;
    route->phase = FT_NATIVE_ROUTE_FAILED;
    ft_native_route_cancel(route);
    return fail(problem, error);
}

extern "C" FTNativeResult ft_native_route_commit(FTNativeRoute *route,
                                                 const FTNativeOutputState *state,
                                                 FTNativeError *error) {
    if (!route || !state)
        return fail(failure(FT_NATIVE_FAILURE, FT_NATIVE_INPUT, invalidInput), error);
    if (error)
        *error = {};
    FTNativeError problem{};
    if (!route->startAttempted)
        problem = startRoute(*route, *state, true);
    else {
        problem = updateRoute(*route, *state);
        if (problem.kind == FT_NATIVE_NO_FAILURE &&
            !route->render->realtime.armed.load(std::memory_order_acquire))
            problem = failure(FT_NATIVE_UNAVAILABLE, FT_NATIVE_START, invalidInput);
        if (problem.kind == FT_NATIVE_NO_FAILURE)
            // An armed silent route may have survived an unnoticed topology change; verify the
            // active output member read-only instead of rewriting stream usage on running IO.
            problem = activeOutputError(*route);
        if (problem.kind == FT_NATIVE_NO_FAILURE) {
            route->render->control.minimumRevision.store(state->revision,
                                                         std::memory_order_release);
            route->render->control.permit.store(true, std::memory_order_release);
            route->phase = FT_NATIVE_COMMITTED;
        }
    }
    if (problem.kind == FT_NATIVE_NO_FAILURE)
        return FT_NATIVE_OK;
    route->primary = problem;
    route->phase = FT_NATIVE_ROUTE_FAILED;
    ft_native_route_cancel(route);
    return fail(problem, error);
}

extern "C" FTNativeResult ft_native_route_request_levels(FTNativeRoute *route,
                                                         FTNativeLevels levels) {
    if (!route || !validLevels(levels) || route->cancelled.load(std::memory_order_acquire))
        return FT_NATIVE_FAILED;
    auto lease = callbackSlots.enter(route->cookie);
    if (!lease)
        return FT_NATIVE_FAILED;
    static_cast<RenderState *>(lease.context())->control.levels.publish(levels);
    return FT_NATIVE_OK;
}

extern "C" void ft_native_route_cancel(FTNativeRoute *route) {
    if (!route)
        return;
    route->cancelled.store(true, std::memory_order_release);
    auto lease = callbackSlots.enter(route->cookie);
    if (lease)
        static_cast<RenderState *>(lease.context())
            ->control.permit.store(false, std::memory_order_release);
    callbackSlots.close(route->cookie);
}

extern "C" FTNativeResult ft_native_route_snapshot(const FTNativeRoute *route,
                                                   FTNativeRouteSnapshot *snapshot) {
    if (!route || !snapshot)
        return FT_NATIVE_FAILED;
    *snapshot = route->archive;
    snapshot->phase = route->phase;
    snapshot->accepted_revision = route->accepted;
    if (route->render) {
        // Same serialized NRT lane; never the caller MainActor.
        route->render->control.commands.collect();
        const bool invalidated = route->render->control.invalidated.load(std::memory_order_acquire);
        const bool firstApplied =
            route->render->realtime.firstApplied.load(std::memory_order_acquire);
        const bool armed = route->render->realtime.armed.load(std::memory_order_acquire);
        copyStats(*route->render,
                  *snapshot); // Acquiring firstApplied precedes its revision/stat reads.
        if (route->phase != FT_NATIVE_RETIRING && route->phase != FT_NATIVE_RETIRED &&
            route->phase != FT_NATIVE_ROUTE_FAILED) {
            if (invalidated)
                snapshot->phase = FT_NATIVE_ROUTE_FAILED;
            else if (firstApplied)
                snapshot->phase = FT_NATIVE_FIRST_APPLIED;
            else if (route->phase != FT_NATIVE_COMMITTED && armed)
                snapshot->phase = FT_NATIVE_ARMED;
        }
    }
    if (route->primary.kind != FT_NATIVE_NO_FAILURE)
        snapshot->failure = route->primary;
    snapshot->cleanup_failure = route->cleanup;
    return FT_NATIVE_OK;
}

extern "C" FTNativeResult ft_native_route_enable_timing(FTNativeRoute *route,
                                                        FTNativeError *error) {
    if (error)
        *error = {};
    if (!route || !route->render || route->startAttempted || route->phase != FT_NATIVE_PREPARED ||
        route->cancelled.load(std::memory_order_acquire))
        return fail(failure(FT_NATIVE_FAILURE, FT_NATIVE_INPUT, invalidInput), error);
    if (!route->render->realtime.timing.enable(route->render->control.format.output.sampleRate))
        return fail(failure(FT_NATIVE_UNAVAILABLE, FT_NATIVE_INPUT, invalidInput), error);
    return FT_NATIVE_OK;
}

extern "C" FTNativeResult ft_native_route_timing_snapshot(const FTNativeRoute *route,
                                                          FTNativeTimingSnapshot *snapshot) {
    if (!route || !snapshot)
        return FT_NATIVE_FAILED;
    *snapshot = route->render ? route->render->realtime.timing.snapshot() : route->timingArchive;
    return FT_NATIVE_OK;
}

extern "C" FTNativeResult ft_native_route_observe_hal(const FTNativeRoute *route,
                                                      FTNativeHALObservation *observation) {
    if (!route || !observation || !route->api.observe || !route->aggregate ||
        route->aggregateDestroyRequested || !route->tap || !route->render ||
        !route->render->realtime.timing.isEnabled())
        return FT_NATIVE_FAILED;
    route->api.observe(route->api.context, route->aggregate, route->tap, route->physical,
                       route->tapDescription, route->processes, route->pids, *observation);
    return FT_NATIVE_OK;
}

extern "C" FTNativeResult ft_native_route_invalidation(const FTNativeRoute *route,
                                                       FTNativeInvalidationSnapshot *snapshot) {
    if (!route || !snapshot)
        return FT_NATIVE_FAILED;
    *snapshot = route->render ? invalidationSnapshot(*route->render) : route->invalidationArchive;
    return FT_NATIVE_OK;
}

extern "C" FTNativeResult ft_native_describe_output(const char *uid,
                                                    FTNativeOutputDescription *description,
                                                    FTNativeError *error) {
    if (!uid || !*uid || !description)
        return fail(failure(FT_NATIVE_FAILURE, FT_NATIVE_INPUT, invalidInput), error);
    if (error)
        *error = {};
    OutputDevice device;
    const auto &api = systemHalAPI();
    if (auto problem = api.inspectOutput(api.context, uid, device);
        problem.kind != FT_NATIVE_NO_FAILURE)
        return fail(problem, error);
    *description = {device.id, device.inputChannels, device.outputChannels,
                    device.output.sampleRate,
                    validLayout(device.output) && device.stereoOrderKnown};
    return FT_NATIVE_OK;
}
