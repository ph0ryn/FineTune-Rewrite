#include "AudioDSP/Dynamics.hpp"
#include "RouteState.hpp"
#include <algorithm>
#include <new>
#include <unistd.h>

namespace finetune::runtime {
namespace {

std::mutex ownersWriter;
constinit std::array<FTNativeRoute *, CallbackSlots::capacity> owners{};

FTNativeError verifyProcessBindings(const FTNativeRoute &route) {
    for (std::size_t i = 0; i < route.processes.size(); ++i) {
        std::int32_t pid = 0;
        const auto status = route.api.processPID(route.api.context, route.processes[i], pid);
        if (status != noErr || pid != route.pids[i] || pid <= 0 || pid == getpid())
            return failure(FT_NATIVE_BINDING_CHANGED, FT_NATIVE_RESOLVE_PROCESS, status);
    }
    return {};
}

OSStatus addWatch(FTNativeRoute &route, AudioObjectID object, AudioObjectPropertySelector selector,
                  AudioObjectPropertyScope scope = kAudioObjectPropertyScopeGlobal) {
    const Listener listener{object, {selector, scope, kAudioObjectPropertyElementMain}};
    const auto status = route.api.addListener(route.api.context, object, listener.property,
                                              propertyChanged, route.cookie.opaque());
    if (status == noErr)
        route.listeners.push_back(listener);
    return status;
}

FTNativeError installListeners(FTNativeRoute &route) {
    auto add = [&](AudioObjectID object, AudioObjectPropertySelector selector,
                   AudioObjectPropertyScope scope = kAudioObjectPropertyScopeGlobal) {
        return addWatch(route, object, selector, scope);
    };
    for (auto object : route.processes)
        if (const auto status = add(object, kAudioProcessPropertyPID); status != noErr)
            return failure(FT_NATIVE_FAILURE, FT_NATIVE_INSTALL_LISTENERS, status);
    for (auto object : {route.physical.id, route.aggregate}) {
        if (const auto status = add(object, kAudioDevicePropertyDeviceIsAlive); status != noErr)
            return failure(FT_NATIVE_FAILURE, FT_NATIVE_INSTALL_LISTENERS, status);
        for (auto scope : {kAudioObjectPropertyScopeInput, kAudioObjectPropertyScopeOutput}) {
            for (auto selector : std::array<AudioObjectPropertySelector, 2>{
                     kAudioDevicePropertyStreams, kAudioDevicePropertyStreamConfiguration})
                if (const auto status = add(object, selector, scope); status != noErr)
                    return failure(FT_NATIVE_FAILURE, FT_NATIVE_INSTALL_LISTENERS, status);
        }
    }
    if (const auto status = add(route.physical.id, kAudioDevicePropertyNominalSampleRate);
        status != noErr)
        return failure(FT_NATIVE_FAILURE, FT_NATIVE_INSTALL_LISTENERS, status);
    if (const auto status = add(route.physical.id, kAudioDevicePropertyPreferredChannelsForStereo,
                                kAudioObjectPropertyScopeOutput);
        status != noErr)
        return failure(FT_NATIVE_FAILURE, FT_NATIVE_INSTALL_LISTENERS, status);
    if (const auto status = add(route.tap, kAudioTapPropertyFormat); status != noErr)
        return failure(FT_NATIVE_FAILURE, FT_NATIVE_INSTALL_LISTENERS, status);
    if (route.render->control.format.hasVariableBufferFrames) {
        if (const auto status =
                add(route.aggregate, kAudioDevicePropertyUsesVariableBufferFrameSizes);
            status != noErr)
            return failure(FT_NATIVE_FAILURE, FT_NATIVE_INSTALL_LISTENERS, status);
    }
    // This route's private tap policy is immutable after creation; observe its composition
    // and the active backing member, which can change without a new aggregate identity.
    for (auto selector : std::array<AudioObjectPropertySelector, 7>{
             kAudioAggregateDevicePropertyComposition, kAudioAggregateDevicePropertyTapList,
             kAudioAggregateDevicePropertySubTapList,
             kAudioAggregateDevicePropertyFullSubDeviceList,
             kAudioAggregateDevicePropertyActiveSubDeviceList,
             kAudioAggregateDevicePropertyMainSubDevice, kAudioDevicePropertyBufferFrameSize})
        if (const auto status = add(route.aggregate, selector); status != noErr)
            return failure(FT_NATIVE_FAILURE, FT_NATIVE_INSTALL_LISTENERS, status);
    auto streams = route.physical.outputStreams;
    streams.insert(streams.end(), route.render->control.format.inputStreams.begin(),
                   route.render->control.format.inputStreams.end());
    streams.insert(streams.end(), route.render->control.format.outputStreams.begin(),
                   route.render->control.format.outputStreams.end());
    for (auto stream : streams) {
        for (auto selector :
             {kAudioStreamPropertyVirtualFormat, kAudioStreamPropertyStartingChannel})
            if (const auto status = add(stream, selector); status != noErr)
                return failure(FT_NATIVE_FAILURE, FT_NATIVE_INSTALL_LISTENERS, status);
    }
    return {};
}

FTNativeError recheck(FTNativeRoute &route) {
    if (auto error = binding(route); error.kind != FT_NATIVE_NO_FAILURE)
        return error;
    OutputDevice current;
    if (auto error =
            route.api.inspectOutput(route.api.context, route.physical.uid.c_str(), current);
        error.kind != FT_NATIVE_NO_FAILURE)
        return error;
    if (current.id != route.physical.id || current.uid != route.physical.uid ||
        current.inputChannels != 0 || !current.stereoOrderKnown || current.aggregate ||
        !sameLayout(current.output, route.physical.output) ||
        current.nominalSampleRate != route.physical.nominalSampleRate)
        return failure(FT_NATIVE_BINDING_CHANGED, FT_NATIVE_RESOLVE_OUTPUT);
    TapDescription tap;
    auto status = route.api.inspectTap(route.api.context, route.tap, tap);
    if (status != noErr)
        return failure(FT_NATIVE_BINDING_CHANGED, FT_NATIVE_READ_TAP, status);
    if (auto error = activeOutputError(route); error.kind != FT_NATIVE_NO_FAILURE)
        return error;
    FormatCertificate currentFormat;
    status = route.api.certify(route.api.context, route.aggregate, route.io, current, tap,
                               currentFormat);
    if (status != noErr || !validCertificate(currentFormat, current, tap) ||
        !sameLayout(currentFormat.input, route.render->control.format.input) ||
        !sameLayout(currentFormat.output, route.render->control.format.output) ||
        currentFormat.maximumFrames > route.render->control.format.maximumFrames ||
        currentFormat.subTap != route.render->control.format.subTap ||
        currentFormat.hasVariableBufferFrames !=
            route.render->control.format.hasVariableBufferFrames ||
        currentFormat.inputStreams != route.render->control.format.inputStreams ||
        currentFormat.outputStreams != route.render->control.format.outputStreams)
        return failure(FT_NATIVE_BINDING_CHANGED, FT_NATIVE_CERTIFY_FORMAT, status);
    return binding(route);
}

// The resolved physical output must be exactly the requested, non-aggregate, output-only stereo
// device in a settled format. Returning the failing condition keeps a field failure attributable
// after the device state changed; 0 means the device passed every check.
std::int32_t rejectedOutput(const OutputDevice &physical, const char *requestedUID) {
    if (physical.id == 0 || physical.uid != requestedUID)
        return FT_NATIVE_OUTPUT_IDENTITY_MISMATCH;
    if (physical.inputChannels != 0)
        return FT_NATIVE_OUTPUT_CAPTURE_CHANNELS;
    if (physical.aggregate)
        return FT_NATIVE_OUTPUT_AGGREGATE;
    if (!physical.stereoOrderKnown)
        return FT_NATIVE_OUTPUT_STEREO_ORDER;
    if (!validLayout(physical.output))
        return FT_NATIVE_OUTPUT_LAYOUT;
    if (physical.nominalSampleRate != physical.output.sampleRate)
        return FT_NATIVE_OUTPUT_RATE_MISMATCH;
    return 0;
}

} // namespace

FTNativeRoute *allocateOwner() {
    std::lock_guard lock(ownersWriter);
    for (auto &entry : owners)
        if (!entry) {
            entry = new (std::nothrow) FTNativeRoute;
            return entry;
        }
    return nullptr;
}

void releaseOwner(FTNativeRoute *route) {
    std::lock_guard lock(ownersWriter);
    for (auto &entry : owners)
        if (entry == route) {
            entry = nullptr;
            delete route;
            return;
        }
}

FTNativeError binding(FTNativeRoute &route) {
    if (route.cancelled.load(std::memory_order_acquire))
        return failure(FT_NATIVE_CANCELLED, FT_NATIVE_INPUT);
    if (!route.render || route.render->control.invalidated.load(std::memory_order_acquire))
        return failure(FT_NATIVE_BINDING_CHANGED, FT_NATIVE_CERTIFY_FORMAT);
    const auto error = verifyProcessBindings(route);
    if (error.kind != FT_NATIVE_NO_FAILURE) {
        route.primary = error;
        route.phase = FT_NATIVE_ROUTE_FAILED;
        route.render->control.admission.store(RenderAdmission::closed, std::memory_order_release);
        route.render->realtime.peak.store(0, std::memory_order_relaxed);
        route.render->control.invalidated.store(true, std::memory_order_release);
        callbackSlots.close(route.cookie);
    }
    return error;
}

FTNativeError updateRoute(FTNativeRoute &route, const FTNativeOutputState &state) {
    if (!validLevels(levelsOf(state)))
        return failure(FT_NATIVE_FAILURE, FT_NATIVE_INPUT, invalidInput);
    if (state.revision < route.accepted)
        return failure(FT_NATIVE_CANCELLED, FT_NATIVE_INPUT);
    if (auto error = binding(route); error.kind != FT_NATIVE_NO_FAILURE)
        return error;
    route.render->control.commands.collect();
    if (state.revision == route.accepted)
        return {};
    OwnedProcessing desired;
    if (!OwnedProcessing::copy(state.processing, desired))
        return failure(FT_NATIVE_FAILURE, FT_NATIVE_INPUT, invalidInput);
    auto candidate = std::unique_ptr<StageCommand>(new (std::nothrow) StageCommand);
    if (!candidate)
        return failure(FT_NATIVE_UNAVAILABLE, FT_NATIVE_PREPARE_DSP);
    if (auto error =
            prepareStages(&route.desired, desired, route.render->control.format.input.sampleRate,
                          candidate->stages);
        error.kind != FT_NATIVE_NO_FAILURE)
        return error;
    if (auto error = binding(route); error.kind != FT_NATIVE_NO_FAILURE)
        return error;
    candidate->revision = state.revision;
    candidate->fullLevels = levelsOf(state);
    route.render->control.commands.publish(std::move(candidate));
    route.desired = desired;
    route.accepted = state.revision;
    return {};
}

// Aggregate identity can outlive a different active backing member: Core Audio may restart
// the same private aggregate against another physical device after the original is
// deactivated. Verify the active member itself, not only configured membership.
FTNativeError activeOutputError(FTNativeRoute &route) {
    std::vector<AudioObjectID> members;
    const auto status = route.api.activeSubDevices(route.api.context, route.aggregate, members);
    if (status != noErr)
        return failure(FT_NATIVE_FAILURE, FT_NATIVE_CERTIFY_FORMAT, status);
    if (members.size() != 1 || members.front() != route.physical.id)
        return failure(FT_NATIVE_BINDING_CHANGED, FT_NATIVE_CERTIFY_FORMAT,
                       FT_NATIVE_ACTIVE_OUTPUT_MISMATCH);
    return {};
}

FTNativeError publishAdmission(FTNativeRoute &route, std::uint64_t revision, bool permitted) {
    auto &control = route.render->control;
    // The serialized owner can advance admission, but cancellation or a listener can
    // close it during any HAL read. Never reopen it for an already leased callback.
    auto current = control.admission.load(std::memory_order_acquire);
    const auto next = permitted ? RenderAdmission::permitted : RenderAdmission::muted;
    control.minimumRevision.store(revision, std::memory_order_release);
    if (current != RenderAdmission::closed &&
        control.admission.compare_exchange_strong(current, next, std::memory_order_acq_rel))
        return {};
    if (route.cancelled.load(std::memory_order_acquire))
        return failure(FT_NATIVE_CANCELLED, FT_NATIVE_INPUT);
    return failure(FT_NATIVE_BINDING_CHANGED, FT_NATIVE_CERTIFY_FORMAT);
}

FTNativeError startRoute(FTNativeRoute &route, const FTNativeOutputState &state, bool permitted) {
    if (route.startAttempted)
        return failure(FT_NATIVE_FAILURE, FT_NATIVE_START, invalidInput);
    if (auto error = updateRoute(route, state); error.kind != FT_NATIVE_NO_FAILURE)
        return error;
    if (auto error = recheck(route); error.kind != FT_NATIVE_NO_FAILURE)
        return error;
    auto &render = *route.render;
    FTNativeLevels latest = levelsOf(state), fast{};
    if (render.control.levels.tryRead(fast) && fast.revision >= latest.revision)
        latest = fast;
    // Quiescent before Start: seed latest target directly without touching stage history.
    render.control.pipeline->setGain(latest.target_gain);
    render.control.commands.apply(render.control.pipeline.get(), render.realtime.installedRevision,
                                  render.realtime.cachedFullLevels);
    render.control.commands.collect(); // NRT, before any active audio callback.
    if (auto error = publishAdmission(route, state.revision, permitted);
        error.kind != FT_NATIVE_NO_FAILURE)
        return error;
    route.startAttempted = true;
    const auto status = route.api.start(route.api.context, route.aggregate, route.io);
    if (status != noErr) {
        render.control.admission.store(RenderAdmission::closed, std::memory_order_release);
        return failure(FT_NATIVE_FAILURE, FT_NATIVE_START, status);
    }
    route.phase = permitted ? FT_NATIVE_COMMITTED : FT_NATIVE_STARTED;
    return binding(route);
}

FTNativeResult prepareWithHal(const FTNativeRouteRequest *request, FTNativeRoute **output,
                              FTNativeError *error, const HalAPI &api) {
    if (output)
        *output = nullptr;
    if (error)
        *error = {};
    if (!request || !output)
        return fail(failure(FT_NATIVE_FAILURE, FT_NATIVE_INPUT, invalidInput), error);
    if (request->capture_session == 0)
        return fail(failure(FT_NATIVE_CAPTURE_NOT_REQUESTED, FT_NATIVE_INPUT), error);
    if (!api.hasCaptureUsageDescription(api.context))
        return fail(failure(FT_NATIVE_UNAVAILABLE, FT_NATIVE_USAGE_DESCRIPTION), error);
    if (!request->output_uid || !*request->output_uid || !request->processes ||
        request->process_count == 0 || request->process_count > 256 ||
        request->process_revision == 0 || request->route_generation == 0 ||
        !validLevels(levelsOf(request->initial_state)))
        return fail(failure(FT_NATIVE_FAILURE, FT_NATIVE_INPUT, invalidInput), error);
    OwnedProcessing desired;
    if (!OwnedProcessing::copy(request->initial_state.processing, desired))
        return fail(failure(FT_NATIVE_FAILURE, FT_NATIVE_INPUT, invalidInput), error);
    std::vector<AudioObjectID> selected(request->process_count);
    std::vector<std::int32_t> pids(request->process_count);
    for (std::size_t i = 0; i < selected.size(); ++i) {
        const auto member = request->processes[i];
        if (member.pid <= 0)
            return fail(failure(FT_NATIVE_FAILURE, FT_NATIVE_RESOLVE_PROCESS, invalidInput), error);
        if (member.pid == getpid())
            return fail(failure(FT_NATIVE_UNSUPPORTED, FT_NATIVE_RESOLVE_PROCESS, invalidInput),
                        error);
        selected[i] = member.object_id;
        pids[i] = member.pid;
    }
    auto sorted = selected;
    std::sort(sorted.begin(), sorted.end());
    if (sorted.front() == 0 || std::adjacent_find(sorted.begin(), sorted.end()) != sorted.end())
        return fail(failure(FT_NATIVE_FAILURE, FT_NATIVE_RESOLVE_PROCESS, invalidInput), error);
    OutputDevice physical;
    if (auto problem = api.inspectOutput(api.context, request->output_uid, physical);
        problem.kind != FT_NATIVE_NO_FAILURE)
        return fail(problem, error);
    if (const auto rejection = rejectedOutput(physical, request->output_uid); rejection != 0)
        return fail(failure(FT_NATIVE_UNSUPPORTED, FT_NATIVE_RESOLVE_OUTPUT, rejection), error);
    auto *route = allocateOwner();
    if (!route)
        return fail(failure(FT_NATIVE_UNAVAILABLE, FT_NATIVE_INPUT), error);
    route->api = api;
    route->physical = std::move(physical);
    route->processes = std::move(selected);
    route->pids = std::move(pids);
    route->desired = desired;
    auto abort = [&](FTNativeError problem) {
        route->primary = problem;
        route->phase = FT_NATIVE_ROUTE_FAILED;
        FTNativeError cleanup{};
        const auto result = ft_native_route_retire(route, &cleanup);
        if (result == FT_NATIVE_OK) {
            ft_native_route_release(route);
        } else
            *output = route;
        return fail(problem, error);
    };
    // Output inspection and admission may have blocked since the producer saw these members.
    if (auto problem = verifyProcessBindings(*route); problem.kind != FT_NATIVE_NO_FAILURE)
        return abort(problem);
    auto status = api.createTap(api.context, route->processes.data(),
                                static_cast<UInt32>(route->processes.size()), route->tap);
    if (status != noErr)
        return abort(failure(FT_NATIVE_FAILURE, FT_NATIVE_CREATE_TAP, status));
    if (route->tap == 0)
        return abort(
            failure(FT_NATIVE_BINDING_CHANGED, FT_NATIVE_CREATE_TAP, FT_NATIVE_TAP_NOT_FOUND));
    status = api.inspectTap(api.context, route->tap, route->tapDescription);
    if (status != noErr)
        return abort(failure(FT_NATIVE_FAILURE, FT_NATIVE_READ_TAP, status));
    if (route->tapDescription.uid.empty() || !nativeFloat32Format(route->tapDescription.format) ||
        route->tapDescription.format.mChannelsPerFrame != 2)
        return abort(failure(FT_NATIVE_UNSUPPORTED, FT_NATIVE_READ_TAP, invalidFormat));
    // Rate compatibility depends on the output binding, which can change with Bluetooth profiles.
    if (route->tapDescription.format.mSampleRate != route->physical.output.sampleRate)
        return abort(failure(FT_NATIVE_UNSUPPORTED, FT_NATIVE_CERTIFY_FORMAT, invalidFormat));
    status = api.createAggregate(api.context, route->physical, route->tapDescription.uid.c_str(),
                                 route->aggregate, route->unresolvedAggregateUID);
    if (route->aggregate)
        route->unresolvedAggregateUID.clear();
    if (status != noErr || route->aggregate == 0)
        return abort(failure(FT_NATIVE_FAILURE, FT_NATIVE_CREATE_AGGREGATE, status));
    route->render.reset(new (std::nothrow) RenderState(levelsOf(request->initial_state)));
    if (!route->render)
        return abort(failure(FT_NATIVE_UNAVAILABLE, FT_NATIVE_PREPARE_DSP));
    {
        std::lock_guard lock(registryWriter);
        route->cookie = callbackSlots.publish(route->render.get());
    }
    if (!route->cookie.valid())
        return abort(failure(FT_NATIVE_UNAVAILABLE, FT_NATIVE_PREPARE_DSP));
    status = api.createIOProc(api.context, route->aggregate, audioCallback, route->cookie.opaque(),
                              route->io);
    if (status != noErr || !route->io)
        return abort(failure(FT_NATIVE_FAILURE, FT_NATIVE_CREATE_IOPROC, status));
    status = api.certify(api.context, route->aggregate, route->io, route->physical,
                         route->tapDescription, route->render->control.format);
    if (status != noErr)
        return abort(failure(FT_NATIVE_FAILURE, FT_NATIVE_CERTIFY_FORMAT, status));
    auto &render = *route->render;
    if (!validCertificate(render.control.format, route->physical, route->tapDescription))
        return abort(failure(FT_NATIVE_UNSUPPORTED, FT_NATIVE_CERTIFY_FORMAT, invalidFormat));
    if (auto problem = activeOutputError(*route); problem.kind != FT_NATIVE_NO_FAILURE)
        return abort(problem);
    const bool needsInputScratch = render.control.format.input.bufferCount != 1;
    if (needsInputScratch)
        render.control.input.reset(
            new (std::nothrow) float[render.control.format.maximumFrames * 2]);
    render.control.output.reset(new (std::nothrow) float[render.control.format.maximumFrames * 2]);
    render.control.pipeline.reset(new (std::nothrow)
                                      RoutePipelineGraph(request->initial_state.target_gain));
    if ((needsInputScratch && !render.control.input) || !render.control.output ||
        !render.control.pipeline)
        return abort(failure(FT_NATIVE_UNAVAILABLE, FT_NATIVE_PREPARE_DSP));
    PreparedPipelineStages initial;
    if (auto problem =
            prepareStages(nullptr, desired, render.control.format.input.sampleRate, initial);
        problem.kind != FT_NATIVE_NO_FAILURE)
        return abort(problem);
    render.control.pipeline->swapStages(initial);
    render.realtime.installedRevision = request->initial_state.revision;
    render.control.aggregate = route->aggregate;
    render.control.coefficient = finetune::dsp::timeConstantCoefficient(
        30, 1000.0F / static_cast<float>(render.control.format.input.sampleRate));
    route->accepted = request->initial_state.revision;
    if (auto problem = installListeners(*route); problem.kind != FT_NATIVE_NO_FAILURE)
        return abort(problem);
    if (auto problem = recheck(*route); problem.kind != FT_NATIVE_NO_FAILURE)
        return abort(problem);
    *output = route;
    return FT_NATIVE_OK;
}

} // namespace finetune::runtime
