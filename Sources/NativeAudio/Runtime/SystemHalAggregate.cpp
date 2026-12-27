// SPDX-License-Identifier: MIT
// Pure C++ non-real-time CoreAudio aggregate and device inspection operations.
#include "AggregateTapPolicy.hpp"
#include "CoreAudioProps.hpp"

namespace finetune::runtime::hal {
namespace {

bool oneString(CFArrayRef list, const std::string &expected) {
    if (!list || CFGetTypeID(list) != CFArrayGetTypeID() || CFArrayGetCount(list) != 1)
        return false;
    const auto value = CFArrayGetValueAtIndex(list, 0);
    std::string observed;
    return value && copyString(static_cast<CFStringRef>(value), observed) == noErr &&
           observed == expected;
}

OSStatus streamUsage(AudioObjectID device, AudioDeviceIOProcID io, AudioObjectPropertyScope scope,
                     std::size_t count) {
    const auto bytes =
        offsetof(AudioHardwareIOProcStreamUsage, mStreamIsOn) + count * sizeof(UInt32);
    std::vector<std::byte> storage(bytes);
    auto *usage = reinterpret_cast<AudioHardwareIOProcStreamUsage *>(storage.data());
    usage->mIOProc = reinterpret_cast<void *>(io);
    usage->mNumberStreams = static_cast<UInt32>(count);
    for (std::size_t n = 0; n < count; ++n)
        usage->mStreamIsOn[n] = 1;
    auto property = address(kAudioDevicePropertyIOProcStreamUsage, scope);
    auto status = AudioObjectSetPropertyData(device, &property, 0, nullptr,
                                             static_cast<UInt32>(bytes), usage);
    if (status != noErr)
        return certificationFailure(status, "certifyFormat.streamUsage",
                                    "AudioObjectSetPropertyData", property);
    UInt32 actual = static_cast<UInt32>(bytes);
    status = AudioObjectGetPropertyData(device, &property, 0, nullptr, &actual, usage);
    if (status != noErr)
        return certificationFailure(status, "certifyFormat.streamUsage",
                                    "AudioObjectGetPropertyData", property);
    if (actual != bytes || usage->mNumberStreams != count)
        return kAudioHardwareBadPropertySizeError;
    for (std::size_t n = 0; n < count; ++n)
        if (!usage->mStreamIsOn[n])
            return kAudioHardwareIllegalOperationError;
    return noErr;
}

} // namespace

bool hasUsage(void *) {
    const auto bundle = CFBundleGetMainBundle();
    const auto value =
        bundle
            ? CFBundleGetValueForInfoDictionaryKey(bundle, CFSTR("NSAudioCaptureUsageDescription"))
            : nullptr;
    return value && CFGetTypeID(value) == CFStringGetTypeID() &&
           CFStringGetLength(static_cast<CFStringRef>(value)) != 0;
}

OSStatus processPID(void *, AudioObjectID object, std::int32_t &pid) {
    return scalar(object, kAudioProcessPropertyPID, pid);
}

FTNativeError inspectOutput(void *, const char *uid, OutputDevice &output) {
    const auto text = CFStringCreateWithCString(nullptr, uid, kCFStringEncodingUTF8);
    CFGuard guard(text);
    if (!text)
        return failure(FT_NATIVE_UNSUPPORTED, FT_NATIVE_RESOLVE_OUTPUT);
    auto status = translateDevice(text, output.id);
    if (status != noErr || output.id == kAudioObjectUnknown)
        return failure(FT_NATIVE_UNAVAILABLE, FT_NATIVE_RESOLVE_OUTPUT, status);
    status = stringProperty(output.id, kAudioDevicePropertyDeviceUID, output.uid);
    if (status != noErr)
        return failure(FT_NATIVE_FAILURE, FT_NATIVE_RESOLVE_OUTPUT, status);
    std::vector<UInt32> inputs;
    status = channelConfiguration(output.id, kAudioObjectPropertyScopeInput, inputs);
    if (status != noErr)
        return failure(FT_NATIVE_FAILURE, FT_NATIVE_RESOLVE_OUTPUT, status);
    for (const auto count : inputs)
        output.inputChannels += count;
    AudioClassID type = 0;
    status = scalar(output.id, kAudioObjectPropertyClass, type);
    if (status != noErr)
        return failure(FT_NATIVE_FAILURE, FT_NATIVE_RESOLVE_OUTPUT, status);
    output.aggregate = type == kAudioAggregateDeviceClassID;
    status = scalar(output.id, kAudioDevicePropertyNominalSampleRate, output.nominalSampleRate);
    if (status != noErr)
        return failure(FT_NATIVE_FAILURE, FT_NATIVE_RESOLVE_OUTPUT, status);
    status = layout(output.id, kAudioObjectPropertyScopeOutput, output.output, output.outputStreams,
                    &output.outputChannels);
    if (status != noErr)
        return failure(FT_NATIVE_FAILURE, FT_NATIVE_RESOLVE_OUTPUT, status);
    UInt32 stereo[2]{};
    auto stereoProperty =
        address(kAudioDevicePropertyPreferredChannelsForStereo, kAudioObjectPropertyScopeOutput);
    UInt32 bytes = sizeof(stereo);
    status = AudioObjectGetPropertyData(output.id, &stereoProperty, 0, nullptr, &bytes, stereo);
    output.stereoOrderKnown =
        status == noErr && bytes == sizeof(stereo) && stereo[0] == 1 && stereo[1] == 2;
    return {};
}

OSStatus inspectTap(void *, AudioObjectID tap, TapDescription &output) {
    output.id = tap;
    auto status = stringProperty(tap, kAudioTapPropertyUID, output.uid);
    return status == noErr ? scalar(tap, kAudioTapPropertyFormat, output.format) : status;
}

OSStatus createAggregate(void *, const OutputDevice &physical, const char *tapUID,
                         AudioObjectID &aggregate, std::string &uid) {
    auto subDevice = CFDictionaryCreateMutable(nullptr, 0, &kCFTypeDictionaryKeyCallBacks,
                                               &kCFTypeDictionaryValueCallBacks);
    auto tap = CFDictionaryCreateMutable(nullptr, 0, &kCFTypeDictionaryKeyCallBacks,
                                         &kCFTypeDictionaryValueCallBacks);
    auto composition = CFDictionaryCreateMutable(nullptr, 0, &kCFTypeDictionaryKeyCallBacks,
                                                 &kCFTypeDictionaryValueCallBacks);
    CFGuard a(subDevice), b(tap), c(composition);
    auto destination =
        CFStringCreateWithCString(nullptr, physical.uid.c_str(), kCFStringEncodingUTF8);
    auto source = CFStringCreateWithCString(nullptr, tapUID, kCFStringEncodingUTF8);
    auto uuid = CFUUIDCreate(nullptr);
    CFGuard d(destination), e(source), f(uuid);
    auto identifier = uuid ? CFUUIDCreateString(nullptr, uuid) : nullptr;
    CFGuard g(identifier);
    const SInt32 zero = 0, one = 1, quality = kAudioAggregateDriftCompensationHighQuality;
    auto off = CFNumberCreate(nullptr, kCFNumberSInt32Type, &zero);
    auto on = CFNumberCreate(nullptr, kCFNumberSInt32Type, &one);
    auto driftQuality = CFNumberCreate(nullptr, kCFNumberSInt32Type, &quality);
    CFGuard h(off), i(on), j(driftQuality);
    if (!subDevice || !tap || !composition || !destination || !source || !uuid || !identifier ||
        !off || !on || !driftQuality)
        return kAudioHardwareUnspecifiedError;
    CFDictionarySetValue(subDevice, CFSTR(kAudioSubDeviceUIDKey), destination);
    CFDictionarySetValue(subDevice, CFSTR(kAudioSubDeviceInputChannelsKey), off);
    CFDictionarySetValue(tap, CFSTR(kAudioSubTapUIDKey), source);
    CFDictionarySetValue(tap, CFSTR(kAudioSubTapDriftCompensationKey),
                         expectedDriftCompensation(physical) ? on : off);
    CFDictionarySetValue(tap, CFSTR(kAudioSubTapDriftCompensationQualityKey), driftQuality);
    const void *members[]{subDevice}, *taps[]{tap};
    auto memberList = CFArrayCreate(nullptr, members, 1, &kCFTypeArrayCallBacks);
    auto tapList = CFArrayCreate(nullptr, taps, 1, &kCFTypeArrayCallBacks);
    CFGuard k(memberList), l(tapList);
    if (!memberList || !tapList)
        return kAudioHardwareUnspecifiedError;
    CFDictionarySetValue(composition, CFSTR(kAudioAggregateDeviceNameKey),
                         CFSTR("FineTune Process Route"));
    CFDictionarySetValue(composition, CFSTR(kAudioAggregateDeviceUIDKey), identifier);
    CFDictionarySetValue(composition, CFSTR(kAudioAggregateDeviceMainSubDeviceKey), destination);
    CFDictionarySetValue(composition, CFSTR(kAudioAggregateDeviceClockDeviceKey), destination);
    CFDictionarySetValue(composition, CFSTR(kAudioAggregateDeviceSubDeviceListKey), memberList);
    CFDictionarySetValue(composition, CFSTR(kAudioAggregateDeviceTapListKey), tapList);
    CFDictionarySetValue(composition, CFSTR(kAudioAggregateDeviceIsPrivateKey), on);
    CFDictionarySetValue(composition, CFSTR(kAudioAggregateDeviceIsStackedKey), off);
    CFDictionarySetValue(composition, CFSTR(kAudioAggregateDeviceTapAutoStartKey), off);
    const auto status = copyString(identifier, uid);
    if (status != noErr)
        return status;
    return AudioHardwareCreateAggregateDevice(composition, &aggregate);
}

// The create call can fail in the client after the server installed the private device.
// Verify the exact UID and class even when translation returns an ID.
OSStatus findAggregate(void *, const std::string &uid, AudioObjectID &result) {
    const auto text = CFStringCreateWithCString(nullptr, uid.c_str(), kCFStringEncodingUTF8);
    CFGuard guard(text);
    if (!text)
        return kAudioHardwareUnspecifiedError;
    AudioObjectID translated = kAudioObjectUnknown;
    auto status = translateDevice(text, translated);
    if (status != noErr)
        return status;
    std::vector<AudioObjectID> devices;
    if (translated) {
        devices.push_back(translated);
    } else {
        // A client-side UID lookup miss is the very failure we are recovering from.
        status = array(kAudioObjectSystemObject, kAudioHardwarePropertyDevices, devices);
        if (status != noErr)
            return status;
    }
    for (auto device : devices) {
        AudioClassID type = 0;
        status = scalar(device, kAudioObjectPropertyClass, type);
        if (status != noErr)
            return status;
        if (type != kAudioAggregateDeviceClassID)
            continue;
        std::string actual;
        status = stringProperty(device, kAudioDevicePropertyDeviceUID, actual);
        if (status != noErr)
            return status;
        if (actual == uid) {
            result = device;
            break;
        }
    }
    if (translated && !result)
        return kAudioHardwareIllegalOperationError;
    os_log(OS_LOG_DEFAULT, "FineTune aggregate recovery uid=%{public}s device=%{public}u",
           uid.c_str(), result);
    return noErr;
}

OSStatus activeSubDevices(void *, AudioObjectID aggregate, std::vector<AudioObjectID> &members) {
    return array(aggregate, kAudioAggregateDevicePropertyActiveSubDeviceList, members);
}

OSStatus readAggregateFormat(AudioObjectID aggregate, const OutputDevice &physical,
                             const TapDescription &tap, FormatCertificate &output) {
    CFArrayRef devices = nullptr, taps = nullptr;
    CFStringRef master = nullptr;
    auto status = scalar(aggregate, kAudioAggregateDevicePropertyFullSubDeviceList, devices,
                         kAudioObjectPropertyScopeGlobal, "certifyFormat.aggregate");
    CFGuard a(devices);
    if (status != noErr)
        return status;
    status = scalar(aggregate, kAudioAggregateDevicePropertyTapList, taps,
                    kAudioObjectPropertyScopeGlobal, "certifyFormat.aggregate");
    CFGuard b(taps);
    if (status != noErr)
        return status;
    status = scalar(aggregate, kAudioAggregateDevicePropertyMainSubDevice, master,
                    kAudioObjectPropertyScopeGlobal, "certifyFormat.aggregate");
    CFGuard c(master);
    if (status != noErr)
        return status;
    std::string masterUID;
    status = copyString(master, masterUID);
    if (status != noErr)
        return status;
    output.intendedPhysicalOutput = oneString(devices, physical.uid) && masterUID == physical.uid;
    output.onlyOwnedTapInput = physical.inputChannels == 0 && oneString(taps, tap.uid);
    std::vector<AudioObjectID> subTaps;
    status = array(aggregate, kAudioAggregateDevicePropertySubTapList, subTaps,
                   kAudioObjectPropertyScopeGlobal, "certifyFormat.aggregate");
    if (status != noErr)
        return status;
    if (subTaps.size() != 1 || subTaps.front() == kAudioObjectUnknown)
        return kAudioHardwareUnsupportedOperationError;
    // Active-member identity, not an assumption that child properties are addressable.
    output.subTap = subTaps.front();
    CFDictionaryRef composition = nullptr;
    status = scalar(aggregate, kAudioAggregateDevicePropertyComposition, composition,
                    kAudioObjectPropertyScopeGlobal, "certifyFormat.aggregate");
    CFGuard compositionGuard(composition);
    if (status != noErr)
        return status;
    auto expectedUID = CFStringCreateWithCString(nullptr, tap.uid.c_str(), kCFStringEncodingUTF8);
    CFGuard uidGuard(expectedUID);
    if (!expectedUID)
        return kAudioHardwareUnspecifiedError;
    const auto clock =
        CFDictionaryGetValue(composition, CFSTR(kAudioAggregateDeviceClockDeviceKey));
    if (!clock || CFGetTypeID(clock) != CFStringGetTypeID() ||
        copyString(static_cast<CFStringRef>(clock), output.clockDeviceUID) != noErr)
        return kAudioHardwareUnsupportedOperationError;
    CFStringRef clockSource = nullptr;
    if (scalar(aggregate, kAudioAggregateDevicePropertyClockDevice, clockSource,
               kAudioObjectPropertyScopeGlobal, "certifyFormat.clockSource") != noErr)
        return kAudioHardwareUnsupportedOperationError;
    CFGuard sourceGuard(clockSource);
    if (!clockSource || CFGetTypeID(clockSource) != CFStringGetTypeID() ||
        copyString(clockSource, output.clockSourceUID) != noErr)
        return kAudioHardwareUnsupportedOperationError;
    AggregateTapPolicy policy{};
    if (!decodeAggregateTapPolicy(composition, expectedUID, policy))
        return kAudioHardwareUnsupportedOperationError;
    output.subTapDriftCompensation = policy.driftCompensation;
    output.subTapDriftQuality = policy.driftQuality;
    const auto inputOrigin = output.onlyOwnedTapInput && output.intendedPhysicalOutput
                                 ? StreamChannelOrigin::ownedTapInput
                                 : StreamChannelOrigin::device;
    status = layout(aggregate, kAudioObjectPropertyScopeInput, output.input, output.inputStreams,
                    nullptr, "certifyFormat.inputLayout", inputOrigin);
    if (status != noErr)
        return status;
    status = layout(aggregate, kAudioObjectPropertyScopeOutput, output.output, output.outputStreams,
                    nullptr, "certifyFormat.outputLayout");
    if (status != noErr)
        return status;
    // Certify actual IO capacity, not the device's configurable frame-size range.
    UInt32 currentFrames = 0;
    status = scalar(aggregate, kAudioDevicePropertyBufferFrameSize, currentFrames,
                    kAudioObjectPropertyScopeGlobal, "certifyFormat.aggregate");
    if (status != noErr)
        return status;
    if (currentFrames == 0 || currentFrames > 65536)
        return kAudioHardwareUnsupportedOperationError;
    output.maximumFrames = currentFrames;
    const AudioObjectPropertyAddress variableProperty{
        kAudioDevicePropertyUsesVariableBufferFrameSizes, kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain};
    output.hasVariableBufferFrames = AudioObjectHasProperty(aggregate, &variableProperty);
    if (output.hasVariableBufferFrames) {
        UInt32 largest = 0;
        status = scalar(aggregate, kAudioDevicePropertyUsesVariableBufferFrameSizes, largest,
                        kAudioObjectPropertyScopeGlobal, "certifyFormat.aggregate");
        if (status != noErr)
            return status; // Only absence selects fixed buffers; read failure is an error.
        if (largest < currentFrames || largest > 65536)
            return kAudioHardwareUnsupportedOperationError;
        output.maximumFrames = largest;
    }
    return noErr;
}

OSStatus certify(void *, AudioObjectID aggregate, AudioDeviceIOProcID io,
                 const OutputDevice &physical, const TapDescription &tap,
                 FormatCertificate &output) {
    auto status = readAggregateFormat(aggregate, physical, tap, output);
    if (status != noErr)
        return status;
    status = streamUsage(aggregate, io, kAudioObjectPropertyScopeInput, output.inputStreams.size());
    if (status != noErr)
        return status;
    status =
        streamUsage(aggregate, io, kAudioObjectPropertyScopeOutput, output.outputStreams.size());
    output.ioStreamsEnabled = status == noErr;
    return status;
}

OSStatus objectPresent(void *, AudioObjectID object, bool &present) {
    AudioClassID type = 0;
    const auto status = scalar(object, kAudioObjectPropertyClass, type);
    if (status == kAudioHardwareBadObjectError) {
        present = false;
        return noErr;
    }
    if (status == noErr)
        present = true;
    return status;
}

} // namespace finetune::runtime::hal
