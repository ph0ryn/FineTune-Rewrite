// SPDX-License-Identifier: MIT
// Non-real-time CoreAudio/CoreFoundation property helpers. Never called by an IOProc.
#pragma once

#include "HalAPI.hpp"
#include "StreamLayout.hpp"
#include <os/log.h>
#include <string>
#include <vector>

namespace finetune::runtime::hal {

struct CFGuard {
    CFTypeRef value = nullptr;
    explicit CFGuard(CFTypeRef object) : value(object) {}
    ~CFGuard() {
        if (value)
            CFRelease(value);
    }
    CFGuard(const CFGuard &) = delete;
    CFGuard &operator=(const CFGuard &) = delete;
};

inline AudioObjectPropertyAddress
address(AudioObjectPropertySelector selector,
        AudioObjectPropertyScope scope = kAudioObjectPropertyScopeGlobal) {
    return {selector, scope, kAudioObjectPropertyElementMain};
}

inline OSStatus certificationFailure(OSStatus status, const char *role, const char *api,
                                     const AudioObjectPropertyAddress &property) {
    if (role && status != noErr)
        os_log_error(OS_LOG_DEFAULT,
                     "FineTune certifyFormat role=%{public}s api=%{public}s selector=0x%{public}x "
                     "scope=0x%{public}x native_code=%{public}d",
                     role, api, property.mSelector, property.mScope, status);
    return status;
}

template <class T>
OSStatus scalar(AudioObjectID object, AudioObjectPropertySelector selector, T &value,
                AudioObjectPropertyScope scope = kAudioObjectPropertyScopeGlobal,
                const char *role = nullptr) {
    auto property = address(selector, scope);
    UInt32 bytes = sizeof(T);
    const auto status = AudioObjectGetPropertyData(object, &property, 0, nullptr, &bytes, &value);
    if (status != noErr)
        return certificationFailure(status, role, "AudioObjectGetPropertyData", property);
    return bytes == sizeof(T) ? OSStatus{0}
                              : static_cast<OSStatus>(kAudioHardwareBadPropertySizeError);
}

template <class T>
OSStatus array(AudioObjectID object, AudioObjectPropertySelector selector, std::vector<T> &values,
               AudioObjectPropertyScope scope = kAudioObjectPropertyScopeGlobal,
               const char *role = nullptr) {
    auto property = address(selector, scope);
    UInt32 bytes = 0;
    auto status = AudioObjectGetPropertyDataSize(object, &property, 0, nullptr, &bytes);
    if (status != noErr)
        return certificationFailure(status, role, "AudioObjectGetPropertyDataSize", property);
    if (bytes % sizeof(T) != 0)
        return kAudioHardwareBadPropertySizeError;
    values.resize(bytes / sizeof(T));
    if (bytes == 0)
        return noErr;
    status = AudioObjectGetPropertyData(object, &property, 0, nullptr, &bytes, values.data());
    if (status == noErr && bytes % sizeof(T) == 0)
        values.resize(bytes / sizeof(T));
    if (status != noErr)
        return certificationFailure(status, role, "AudioObjectGetPropertyData", property);
    return bytes % sizeof(T) == 0 ? OSStatus{0}
                                  : static_cast<OSStatus>(kAudioHardwareBadPropertySizeError);
}

inline OSStatus copyString(CFStringRef value, std::string &output) {
    if (!value || CFGetTypeID(value) != CFStringGetTypeID())
        return kAudioHardwareIllegalOperationError;
    const auto capacity =
        CFStringGetMaximumSizeForEncoding(CFStringGetLength(value), kCFStringEncodingUTF8) + 1;
    if (capacity <= 0)
        return kAudioHardwareIllegalOperationError;
    std::vector<char> bytes(static_cast<std::size_t>(capacity));
    if (!CFStringGetCString(value, bytes.data(), capacity, kCFStringEncodingUTF8))
        return kAudioHardwareIllegalOperationError;
    output.assign(bytes.data());
    return noErr;
}

inline OSStatus stringProperty(AudioObjectID object, AudioObjectPropertySelector selector,
                               std::string &value) {
    CFStringRef text = nullptr;
    const auto status = scalar(object, selector, text);
    CFGuard guard(text);
    return status == noErr ? copyString(text, value) : status;
}

inline OSStatus channelConfiguration(AudioObjectID object, AudioObjectPropertyScope scope,
                                     std::vector<UInt32> &channels, const char *role = nullptr) {
    auto property = address(kAudioDevicePropertyStreamConfiguration, scope);
    UInt32 bytes = 0;
    auto status = AudioObjectGetPropertyDataSize(object, &property, 0, nullptr, &bytes);
    if (status != noErr)
        return certificationFailure(status, role, "AudioObjectGetPropertyDataSize", property);
    if (bytes < offsetof(AudioBufferList, mBuffers))
        return kAudioHardwareBadPropertySizeError;
    std::vector<std::byte> storage(bytes);
    status = AudioObjectGetPropertyData(object, &property, 0, nullptr, &bytes, storage.data());
    if (status != noErr)
        return certificationFailure(status, role, "AudioObjectGetPropertyData", property);
    const auto *buffers = reinterpret_cast<const AudioBufferList *>(storage.data());
    const auto needed =
        offsetof(AudioBufferList, mBuffers) + sizeof(AudioBuffer) * buffers->mNumberBuffers;
    if (needed > bytes)
        return kAudioHardwareBadPropertySizeError;
    channels.clear();
    for (UInt32 i = 0; i < buffers->mNumberBuffers; ++i)
        channels.push_back(buffers->mBuffers[i].mNumberChannels);
    return noErr;
}

inline OSStatus layout(AudioObjectID device, AudioObjectPropertyScope scope, StereoLayout &result,
                       std::vector<AudioObjectID> &streams, std::uint32_t *totalChannels = nullptr,
                       const char *role = nullptr,
                       StreamChannelOrigin origin = StreamChannelOrigin::device) {
    std::vector<UInt32> channels;
    auto status = channelConfiguration(device, scope, channels, role);
    if (status != noErr)
        return status;
    status = array(device, kAudioDevicePropertyStreams, streams, scope, role);
    if (status != noErr)
        return status;
    result = {};
    if (totalChannels) {
        *totalChannels = 0;
        for (const auto count : channels)
            *totalChannels += count;
    }
    if (!((channels.size() == 1 && channels[0] == 2) ||
          (channels.size() == 2 && channels[0] == 1 && channels[1] == 1)))
        return noErr;
    if (streams.empty() || streams.size() > 2)
        return noErr;
    std::vector<StreamFormatObservation> observed;
    for (const auto stream : streams) {
        StreamFormatObservation value{};
        status = scalar(stream, kAudioStreamPropertyVirtualFormat, value.format,
                        kAudioObjectPropertyScopeGlobal, role);
        if (status != noErr)
            return status;
        status = scalar(stream, kAudioStreamPropertyStartingChannel, value.firstChannel,
                        kAudioObjectPropertyScopeGlobal, role);
        if (status != noErr)
            return status;
        observed.push_back(value);
    }
    result = decodeStereoLayout(channels, observed, origin);
    return noErr;
}

inline OSStatus translateDevice(CFStringRef uid, AudioObjectID &device) {
    auto property = address(kAudioHardwarePropertyTranslateUIDToDevice);
    UInt32 bytes = sizeof(device);
    auto status = AudioObjectGetPropertyData(kAudioObjectSystemObject, &property, sizeof(uid), &uid,
                                             &bytes, &device);
    if (status != noErr)
        return status;
    return bytes == sizeof(device) ? OSStatus{0} : OSStatus{kAudioHardwareBadPropertySizeError};
}

// Aggregate / device HAL operations implemented in SystemHalAggregate.cpp.
bool hasUsage(void *);
OSStatus processPID(void *, AudioObjectID object, std::int32_t &pid);
FTNativeError inspectOutput(void *, const char *uid, OutputDevice &output);
OSStatus inspectTap(void *, AudioObjectID tap, TapDescription &output);
OSStatus createAggregate(void *, const OutputDevice &physical, const char *tapUID,
                         AudioObjectID &aggregate, std::string &uid);
OSStatus findAggregate(void *, const std::string &uid, AudioObjectID &result);
OSStatus activeSubDevices(void *, AudioObjectID aggregate, std::vector<AudioObjectID> &members);
OSStatus readAggregateFormat(AudioObjectID aggregate, const OutputDevice &physical,
                             const TapDescription &tap, FormatCertificate &output);
OSStatus certify(void *, AudioObjectID aggregate, AudioDeviceIOProcID io,
                 const OutputDevice &physical, const TapDescription &tap,
                 FormatCertificate &output);
OSStatus objectPresent(void *, AudioObjectID object, bool &present);

} // namespace finetune::runtime::hal
