#include "RouteState.hpp"
#include <mach/message.h>

using namespace finetune::runtime;

extern "C" FTNativeResult ft_native_route_retire(FTNativeRoute *route, FTNativeError *error) {
    if (!route)
        return fail(failure(FT_NATIVE_FAILURE, FT_NATIVE_INPUT, invalidInput), error);
    if (error)
        *error = {};
    if (route->phase == FT_NATIVE_RETIRED)
        return FT_NATIVE_OK;
    const bool abortingPrepare = route->phase == FT_NATIVE_ROUTE_FAILED;
    ft_native_route_cancel(route);
    route->phase = FT_NATIVE_RETIRING;
    if (route->render) {
        if (route->cookie.valid()) {
            ReclaimResult result;
            {
                std::lock_guard lock(registryWriter);
                result = callbackSlots.reclaim(route->cookie);
            }
            if (result.state == ReclaimState::pendingReaders)
                return FT_NATIVE_PENDING;
            if (result.state != ReclaimState::reclaimed)
                return fail(failure(FT_NATIVE_FAILURE, FT_NATIVE_INPUT, invalidInput), error);
        }
        copyStats(*route->render, route->archive);
        route->timingArchive = route->render->realtime.timing.snapshot();
        route->invalidationArchive = invalidationSnapshot(*route->render);
        route->render
            .reset(); // All DSP/stage/window/scratch destruction is NRT after actual reader-zero.
    }
    const auto confirmedAbsent = [&](AudioObjectID object) {
        bool present = true;
        return route->api.objectPresent(route->api.context, object, present) == noErr && !present;
    };
    auto cleanup = [&](OSStatus status, FTNativeOperation operation,
                       AudioObjectID object = kAudioObjectUnknown) {
        if (status == noErr || status == kAudioHardwareBadObjectError)
            return FT_NATIVE_OK;
        // The server may exit mid-retirement. Failed IPC does not certify resource loss;
        // confirm absence through HAL, or keep the owner while the connection recovers.
        if (status == MACH_SEND_INVALID_DEST) {
            if (object != kAudioObjectUnknown && confirmedAbsent(object))
                return FT_NATIVE_OK;
            // Existing retirement monitors poll pending work at 20 ms.
            constexpr unsigned maxDisconnectedPolls = 50;
            if (route->disconnectedCleanupPolls < maxDisconnectedPolls) {
                ++route->disconnectedCleanupPolls;
                return FT_NATIVE_PENDING;
            }
        }
        const auto problem = failure(FT_NATIVE_FAILURE, operation, status);
        if (route->cleanup.kind == FT_NATIVE_NO_FAILURE)
            route->cleanup = problem;
        return fail(problem, error);
    };
    // Device APIs can report !dev after external removal of our private aggregate.
    auto aggregateDeviceCleanup = [&](OSStatus status, FTNativeOperation operation) {
        if (status == kAudioHardwareBadDeviceError && confirmedAbsent(route->aggregate))
            return FT_NATIVE_OK;
        return cleanup(status, operation, route->aggregate);
    };
    if (route->startAttempted && !route->stopped && route->io) {
        const auto result = aggregateDeviceCleanup(
            route->api.stop(route->api.context, route->aggregate, route->io), FT_NATIVE_STOP);
        if (result != FT_NATIVE_OK)
            return result;
        route->stopped = true;
    }
    if (route->io) {
        const auto result = aggregateDeviceCleanup(
            route->api.destroyIOProc(route->api.context, route->aggregate, route->io),
            FT_NATIVE_DESTROY_IOPROC);
        if (result != FT_NATIVE_OK)
            return result;
        route->io = nullptr;
    }
    while (!route->listeners.empty()) {
        const auto listener = route->listeners.back();
        const auto result = cleanup(route->api.removeListener(route->api.context, listener.object,
                                                              listener.property, propertyChanged,
                                                              route->cookie.opaque()),
                                    FT_NATIVE_REMOVE_LISTENER, listener.object);
        if (result != FT_NATIVE_OK)
            return result;
        route->listeners.pop_back();
    }
    if (!route->unresolvedAggregateUID.empty()) {
        AudioObjectID recovered = kAudioObjectUnknown;
        const auto status =
            route->api.findAggregate(route->api.context, route->unresolvedAggregateUID, recovered);
        if (status != noErr) {
            // A bad object during enumeration may be an unrelated disappearing device.
            route->cleanup = failure(FT_NATIVE_FAILURE, FT_NATIVE_AWAIT_AGGREGATE_REMOVAL, status);
            return fail(route->cleanup, error);
        }
        // The client may still have the inventory that caused create to fail. Require a
        // fresh observation on the retirement lane before accepting an empty result.
        if (!recovered && abortingPrepare)
            return FT_NATIVE_PENDING;
        route->aggregate = recovered;
        route->unresolvedAggregateUID.clear();
    }
    if (route->aggregate) {
        if (!route->aggregateDestroyRequested) {
            const auto result = aggregateDeviceCleanup(
                route->api.destroyAggregate(route->api.context, route->aggregate),
                FT_NATIVE_DESTROY_AGGREGATE);
            if (result != FT_NATIVE_OK)
                return result;
            route->aggregateDestroyRequested = true;
        }
        bool present = true;
        const auto status = route->api.objectPresent(route->api.context, route->aggregate, present);
        const auto result = cleanup(status, FT_NATIVE_AWAIT_AGGREGATE_REMOVAL);
        if (result != FT_NATIVE_OK)
            return result;
        if (present)
            return FT_NATIVE_PENDING;
        route->aggregate = kAudioObjectUnknown;
    }
    if (route->tap) {
        const auto result = cleanup(route->api.destroyTap(route->api.context, route->tap),
                                    FT_NATIVE_DESTROY_TAP, route->tap);
        if (result != FT_NATIVE_OK)
            return result;
        route->tap = kAudioObjectUnknown;
    }
    route->phase = FT_NATIVE_RETIRED;
    return FT_NATIVE_OK;
}

extern "C" FTNativeResult ft_native_route_release(FTNativeRoute *route) {
    if (!route)
        return FT_NATIVE_FAILED;
    if (route->phase != FT_NATIVE_RETIRED)
        return FT_NATIVE_PENDING;
    releaseOwner(route);
    return FT_NATIVE_OK;
}
