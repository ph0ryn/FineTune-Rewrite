// SPDX-License-Identifier: MIT
// Non-real-time Objective-C++ boundary for CATapDescription and systemHalAPI().
#include "CoreAudioProps.hpp"
#include <CoreAudio/AudioHardwareTapping.h>
#import <CoreAudio/CATapDescription.h>
#import <Foundation/Foundation.h>
#include <os/log.h>

namespace finetune::runtime {
namespace {

OSStatus createTap(void *, const AudioObjectID *processes, std::uint32_t count,
                   AudioObjectID &tap) {
    @autoreleasepool {
        NSMutableArray<NSNumber *> *objects = [NSMutableArray arrayWithCapacity:count];
        for (UInt32 i = 0; i < count; ++i)
            [objects addObject:@(processes[i])];
        CATapDescription *description =
            [[CATapDescription alloc] initStereoMixdownOfProcesses:objects];
        description.name = @"FineTune Process Route";
        [description setPrivate:YES];
        description.muteBehavior = CATapMutedWhenTapped;
        const auto status = AudioHardwareCreateProcessTap(description, &tap);
#if !__has_feature(objc_arc)
        [description release];
#endif
        return status;
    }
}

// Read back the tap selection independently of the process objects retained at prepare.
void traceCapture(AudioObjectID tap, const std::vector<AudioObjectID> &objects,
                  const std::vector<std::int32_t> &pids) {
    static os_log_t log = os_log_create("com.finetune-rewrite", "AudioRoute");
    @autoreleasepool {
        CFTypeRef value = nullptr;
        auto status = hal::scalar(tap, kAudioTapPropertyDescription, value);
        hal::CFGuard guard(value);
        if (status == noErr && !value)
            status = kAudioHardwareBadObjectError;
        CATapDescription *description = status == noErr ? (__bridge CATapDescription *)value : nil;
        NSArray<NSNumber *> *members = description.processes;
        os_log(log,
               "capture tap=%{public}u descriptionStatus=%{public}d members=%{public}lu "
               "exclusive=%{public}d muteBehavior=%{public}ld",
               tap, status, (unsigned long)members.count, description.isExclusive,
               (long)description.muteBehavior);
        for (size_t i = 0; i < objects.size(); ++i) {
            const auto object = objects[i];
            std::int32_t pid = 0;
            UInt32 running = 0;
            std::vector<AudioObjectID> devices;
            const auto pidStatus = hal::processPID(nullptr, object, pid);
            const auto runningStatus =
                hal::scalar(object, kAudioProcessPropertyIsRunningOutput, running);
            const auto devicesStatus = hal::array(object, kAudioProcessPropertyDevices, devices,
                                                  kAudioObjectPropertyScopeOutput);
            os_log(log,
                   "captureProcess tap=%{public}u object=%{public}u preparedPID=%{public}d "
                   "pidStatus=%{public}d pid=%{public}d listed=%{public}d "
                   "runningStatus=%{public}d runningOutput=%{public}u "
                   "devicesStatus=%{public}d outputs=%{public}zu",
                   tap, object, pids[i], pidStatus, pid, [members containsObject:@(object)],
                   runningStatus, running, devicesStatus, devices.size());
            if (devicesStatus == noErr)
                for (auto device : devices)
                    os_log(log, "captureOutput tap=%{public}u object=%{public}u device=%{public}u",
                           tap, object, device);
        }
    }
}

void observeSystemHAL(void *, AudioObjectID aggregate, AudioObjectID tap,
                      const OutputDevice &physical, const TapDescription &preparedTap,
                      const std::vector<AudioObjectID> &objects,
                      const std::vector<std::int32_t> &pids, FTNativeHALObservation &out) {
    traceCapture(tap, objects, pids);
    out = {};
    out.aggregate_id = aggregate;
    out.tap_id = tap;
    out.physical_id = physical.id;
    TapDescription liveTap;
    out.tap_status = hal::inspectTap(nullptr, tap, liveTap);
    out.tap_rate = liveTap.format.mSampleRate;
    FormatCertificate format;
    // Identify the owned member even if its live tap object can no longer be inspected.
    out.aggregate_status = hal::readAggregateFormat(aggregate, physical, preparedTap, format);
    out.sub_tap_id = format.subTap;
    out.configured_clock_matches = format.clockDeviceUID == physical.uid;
    out.effective_clock_matches = format.clockSourceUID == physical.uid;
    out.drift_compensation = format.subTapDriftCompensation;
    out.drift_quality = format.subTapDriftQuality;
    out.buffer_capacity = format.maximumFrames;
    out.input_rate = format.input.sampleRate;
    out.output_rate = format.output.sampleRate;
    std::vector<AudioObjectID> active;
    out.active_output_status = hal::activeSubDevices(nullptr, aggregate, active);
    out.active_output_matches = active.size() == 1 && active.front() == physical.id;
}

} // namespace

const HalAPI &systemHalAPI() noexcept {
    static const HalAPI api{
        nullptr,
        hal::hasUsage,
        hal::processPID,
        hal::inspectOutput,
        createTap,
        hal::inspectTap,
        [](void *, AudioObjectID tap) { return AudioHardwareDestroyProcessTap(tap); },
        hal::createAggregate,
        hal::findAggregate,
        [](void *, AudioObjectID aggregate) {
            return AudioHardwareDestroyAggregateDevice(aggregate);
        },
        hal::objectPresent,
        [](void *, AudioObjectID device, AudioDeviceIOProc callback, void *data,
           AudioDeviceIOProcID &io) {
            return AudioDeviceCreateIOProcID(device, callback, data, &io);
        },
        [](void *, AudioObjectID device, AudioDeviceIOProcID io) {
            return AudioDeviceDestroyIOProcID(device, io);
        },
        hal::activeSubDevices,
        hal::certify,
        [](void *, AudioObjectID device, AudioDeviceIOProcID io) {
            return AudioDeviceStart(device, io);
        },
        [](void *, AudioObjectID device, AudioDeviceIOProcID io) {
            return AudioDeviceStop(device, io);
        },
        [](void *, AudioObjectID object, AudioObjectPropertyAddress property,
           AudioObjectPropertyListenerProc callback, void *data) {
            return AudioObjectAddPropertyListener(object, &property, callback, data);
        },
        [](void *, AudioObjectID object, AudioObjectPropertyAddress property,
           AudioObjectPropertyListenerProc callback, void *data) {
            return AudioObjectRemovePropertyListener(object, &property, callback, data);
        },
        observeSystemHAL};
    return api;
}

} // namespace finetune::runtime
