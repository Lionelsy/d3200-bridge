//
//  main.cpp
//  BlackHoleTests
//
//  Created by Devin Roth on 2022-06-16.
//
//  Modified 2026-12 by Lionelsy (host-side assertions rewritten for this build).
//  Copyright (c) 2026 Lionelsy.
//
//  This file is part of the D3200Mic driver test target. It is licensed
//  GPL-3.0-only; see ../LICENSE for the full license text. The driver source is
//  included below and compiled into this process, so a complete run never
//  installs the driver, never writes to /Library/Audio/Plug-Ins/HAL, never
//  escalates privileges and never loads anything into coreaudiod.
//

#include <stdio.h>
#include <string.h>

//  The driver is compiled with its factory configuration: kDevice_HasInput and
//  kDevice_HasOutput both default to true inside BlackHole.c and the build does
//  not override them. Do not force a different configuration from this file;
//  the expected object counts below are the factory ones.
#include "../BlackHole/BlackHole.c"

// ---------------------------------------------------------------------------
// Assertion machinery
// ---------------------------------------------------------------------------

//  Every assertion goes through CHECK (or one of the check_* helpers, which
//  count the same way). The run ends by pinning the number of assertions that
//  were executed, so silently deleting one is a failure even when everything
//  that is left passes.

static int gChecks = 0;
static int gFailures = 0;

#define CHECK(condition)                                                        \
    do                                                                          \
    {                                                                           \
        ++gChecks;                                                              \
        if (!(condition))                                                       \
        {                                                                       \
            ++gFailures;                                                        \
            fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #condition);\
        }                                                                       \
    } while (0)

#define CHECK_DEBUG(condition, ...)                                             \
    do                                                                          \
    {                                                                           \
        ++gChecks;                                                              \
        if (!(condition))                                                       \
        {                                                                       \
            ++gFailures;                                                        \
            fprintf(stderr, "FAIL %s:%d: %s -- ", __FILE__, __LINE__, #condition); \
            fprintf(stderr, __VA_ARGS__);                                       \
            fputc('\n', stderr);                                                \
        }                                                                       \
    } while (0)

//  Number of assertions a complete run executes. Pin the value measured on a
//  green run; deleting an assertion lowers the count and fails the run.
static const int kExpectedChecks = 541;

// ---------------------------------------------------------------------------
// Fake host
// ---------------------------------------------------------------------------

//  Initialize() reads the box state from the host. The fake answers the two
//  documented keys with values that can be told apart: the flag key returns a
//  CFBoolean and the name key returns a string. A driver that reads the wrong
//  key cannot end up with the string as the box name, and the recorded key
//  order shows the sequence directly.

#define kMaxRecordedKeys 8
static CFStringRef gCopiedKeys[kMaxRecordedKeys];
static int gCopiedKeyCount = 0;

static OSStatus TestHostCopyFromStorage(AudioServerPlugInHostRef inHost, CFStringRef inKey, CFPropertyListRef* outData)
{
    (void)inHost;

    if (gCopiedKeyCount < kMaxRecordedKeys)
    {
        gCopiedKeys[gCopiedKeyCount] = (CFStringRef)CFRetain(inKey);
        ++gCopiedKeyCount;
    }

    *outData = NULL;
    if (CFEqual(inKey, CFSTR("box acquired")))
    {
        *outData = (CFPropertyListRef)CFRetain(kCFBooleanTrue);
    }
    else if (CFEqual(inKey, CFSTR("box name")))
    {
        *outData = (CFPropertyListRef)CFRetain(CFSTR("Test Box"));
    }
    return 0;
}

static OSStatus TestHostWriteToStorage(AudioServerPlugInHostRef inHost, CFStringRef inKey, CFPropertyListRef inData)
{
    (void)inHost;
    (void)inKey;
    (void)inData;
    return 0;
}

static OSStatus TestHostDeleteFromStorage(AudioServerPlugInHostRef inHost, CFStringRef inKey)
{
    (void)inHost;
    (void)inKey;
    return 0;
}

static OSStatus TestHostRequestDeviceConfigurationChange(AudioServerPlugInHostRef inHost, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo)
{
    (void)inHost;
    (void)inDeviceObjectID;
    (void)inChangeAction;
    (void)inChangeInfo;
    return 0;
}

static OSStatus TestHostPropertiesChanged(AudioServerPlugInHostRef inHost, AudioObjectID inObjectID, UInt32 inNumberAddresses, const AudioObjectPropertyAddress* inAddresses)
{
    (void)inHost;
    (void)inObjectID;
    (void)inNumberAddresses;
    (void)inAddresses;
    return 0;
}

static const AudioServerPlugInHostInterface kTestHost = {
    .PropertiesChanged = TestHostPropertiesChanged,
    .CopyFromStorage = TestHostCopyFromStorage,
    .WriteToStorage = TestHostWriteToStorage,
    .DeleteFromStorage = TestHostDeleteFromStorage,
    .RequestDeviceConfigurationChange = TestHostRequestDeviceConfigurationChange,
};

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

static AudioObjectPropertyAddress make_address(AudioObjectPropertySelector selector, AudioObjectPropertyScope scope)
{
    AudioObjectPropertyAddress address;
    address.mSelector = selector;
    address.mScope = scope;
    address.mElement = kAudioObjectPropertyElementMain;
    return address;
}

static UInt32 read_property_size(AudioObjectID objectID, AudioObjectPropertySelector selector, AudioObjectPropertyScope scope)
{
    AudioObjectPropertyAddress address = make_address(selector, scope);
    UInt32 size = 0;
    CHECK(BlackHole_GetPropertyDataSize(gAudioServerPlugInDriverRef, objectID, 0, &address, 0, NULL, &size) == 0);
    return size;
}

static bool read_f64_property(AudioObjectID objectID, AudioObjectPropertySelector selector, AudioObjectPropertyScope scope, Float64* outValue)
{
    AudioObjectPropertyAddress address = make_address(selector, scope);
    UInt32 size = (UInt32)sizeof(Float64);
    OSStatus status = BlackHole_GetPropertyData(gAudioServerPlugInDriverRef, objectID, 0, &address, 0, NULL, size, &size, outValue);
    return status == 0 && size == (UInt32)sizeof(Float64);
}

static bool cf_string_equals_utf8(CFStringRef string, const char* expected)
{
    char buffer[256];
    if (string == NULL)
    {
        return false;
    }
    if (!CFStringGetCString(string, buffer, (CFIndex)sizeof(buffer), kCFStringEncodingUTF8))
    {
        return false;
    }
    return strcmp(buffer, expected) == 0;
}

static bool copy_cfstring_property(AudioObjectID objectID, AudioObjectPropertySelector selector, CFStringRef* outValue)
{
    AudioObjectPropertyAddress address = make_address(selector, kAudioObjectPropertyScopeGlobal);
    UInt32 size = 0;
    if (BlackHole_GetPropertyDataSize(gAudioServerPlugInDriverRef, objectID, 0, &address, 0, NULL, &size) != 0)
    {
        return false;
    }
    if (size != (UInt32)sizeof(CFStringRef))
    {
        return false;
    }
    *outValue = NULL;
    OSStatus status = BlackHole_GetPropertyData(gAudioServerPlugInDriverRef, objectID, 0, &address, 0, NULL, size, &size, outValue);
    return status == 0 && *outValue != NULL;
}

static UInt32 fetch_object_ids(AudioObjectID objectID, AudioObjectPropertySelector selector, AudioObjectPropertyScope scope, UInt32 requestCount, AudioObjectID* ids)
{
    AudioObjectPropertyAddress address = make_address(selector, scope);
    UInt32 dataSize = requestCount * (UInt32)sizeof(AudioObjectID);
    OSStatus status = BlackHole_GetPropertyData(gAudioServerPlugInDriverRef, objectID, 0, &address, 0, NULL, dataSize, &dataSize, ids);
    CHECK(status == 0);
    return dataSize / (UInt32)sizeof(AudioObjectID);
}

static void check_id_at(const char* label, const AudioObjectID* ids, UInt32 index, AudioObjectID expected)
{
    ++gChecks;
    if (ids[index] != expected)
    {
        ++gFailures;
        fprintf(stderr, "FAIL %s:%d: %s[%u] is %u, expected %u\n", __FILE__, __LINE__, label, index, ids[index], expected);
    }
}

//  Bracket a buffer with a sentinel to catch writes past the announced output
//  size and writes that happen on an error path.
static bool bytes_are_all(const void* buffer, UInt32 start, UInt32 end, unsigned char value)
{
    const unsigned char* bytes = (const unsigned char*)buffer;
    for (UInt32 i = start; i < end; ++i)
    {
        if (bytes[i] != value)
        {
            return false;
        }
    }
    return true;
}

static OSStatus get_plugin_property_data(AudioObjectPropertySelector selector,
                                         UInt32 qualifierSize, const void* qualifier,
                                         UInt32 inDataSize, UInt32* outDataSize, void* outData)
{
    AudioObjectPropertyAddress address = make_address(selector, kAudioObjectPropertyScopeGlobal);
    return BlackHole_GetPropertyData(gAudioServerPlugInDriverRef, kObjectID_PlugIn, 0, &address,
                                     qualifierSize, qualifier, inDataSize, outDataSize, outData);
}

//  A UID translation request carries a CFStringRef in the qualifier. A valid
//  qualifier must resolve to the expected object ID, report exactly
//  sizeof(AudioObjectID) bytes, and leave the bytes after the ID untouched.
static void check_uid_translation_success(const char* label, AudioObjectPropertySelector selector,
                                          CFStringRef uid, AudioObjectID expected, UInt32 requestBytes)
{
    AudioObjectID outIds[4];
    memset(outIds, 0xEE, sizeof(outIds));
    UInt32 outSize = 0;
    OSStatus status = get_plugin_property_data(selector, (UInt32)sizeof(CFStringRef), &uid, requestBytes, &outSize, outIds);
    CHECK_DEBUG(status == 0, "%s: status %d, expected 0", label, (int)status);
    CHECK_DEBUG(outSize == (UInt32)sizeof(AudioObjectID), "%s: outDataSize %u, expected %u",
                label, (unsigned)outSize, (unsigned)sizeof(AudioObjectID));
    CHECK_DEBUG(outIds[0] == expected, "%s: object %u, expected %u",
                label, (unsigned)outIds[0], (unsigned)expected);
    CHECK_DEBUG(bytes_are_all(outIds, (UInt32)sizeof(AudioObjectID), (UInt32)sizeof(outIds), 0xEE),
                "%s: bytes after the object ID were modified", label);
}

//  Any qualifier size other than sizeof(CFStringRef), and a NULL qualifier,
//  must be rejected before the qualifier is dereferenced or the output buffer
//  is written.
static void check_uid_translation_rejected(const char* label, AudioObjectPropertySelector selector,
                                           UInt32 qualifierSize, const void* qualifier)
{
    AudioObjectID outIds[4];
    memset(outIds, 0xEE, sizeof(outIds));
    UInt32 outSize = 0;
    OSStatus status = get_plugin_property_data(selector, qualifierSize, qualifier,
                                               (UInt32)sizeof(AudioObjectID), &outSize, outIds);
    CHECK_DEBUG(status == kAudioHardwareBadPropertySizeError, "%s: status %d, expected %d",
                label, (int)status, (int)kAudioHardwareBadPropertySizeError);
    CHECK_DEBUG(bytes_are_all(outIds, 0, (UInt32)sizeof(outIds), 0xEE),
                "%s: wrote to the output buffer on error", label);
}

//  A valid qualifier paired with an output buffer smaller than
//  sizeof(AudioObjectID) must be rejected without writing anything.
static void check_uid_translation_small_output(const char* label, AudioObjectPropertySelector selector,
                                               CFStringRef uid, UInt32 requestBytes)
{
    AudioObjectID outIds[4];
    memset(outIds, 0xEE, sizeof(outIds));
    UInt32 outSize = 0;
    OSStatus status = get_plugin_property_data(selector, (UInt32)sizeof(CFStringRef), &uid, requestBytes, &outSize, outIds);
    CHECK_DEBUG(status == kAudioHardwareBadPropertySizeError, "%s: status %d, expected %d",
                label, (int)status, (int)kAudioHardwareBadPropertySizeError);
    CHECK_DEBUG(bytes_are_all(outIds, 0, (UInt32)sizeof(outIds), 0xEE),
                "%s: wrote to the output buffer with %u available bytes", label, (unsigned)requestBytes);
}

//  The resource bundle property returns one CFStringRef. A sufficient buffer
//  must receive the empty-string path and report sizeof(CFStringRef); bytes
//  after that slot must keep their sentinel.
static void check_resource_bundle_success(const char* label, UInt32 requestBytes)
{
    CFStringRef result[2];
    memset(result, 0xEE, sizeof(result));
    UInt32 outSize = 0;
    OSStatus status = get_plugin_property_data(kAudioPlugInPropertyResourceBundle, 0, NULL, requestBytes, &outSize, result);
    CHECK_DEBUG(status == 0, "%s: status %d, expected 0", label, (int)status);
    CHECK_DEBUG(outSize == (UInt32)sizeof(CFStringRef), "%s: outDataSize %u, expected %u",
                label, (unsigned)outSize, (unsigned)sizeof(CFStringRef));
    CHECK_DEBUG(result[0] != NULL, "%s: returned a NULL bundle path", label);
    CHECK_DEBUG(cf_string_equals_utf8(result[0], ""), "%s: returned a non-empty bundle path", label);
    CHECK_DEBUG(bytes_are_all(result, (UInt32)sizeof(CFStringRef), (UInt32)sizeof(result), 0xEE),
                "%s: bytes after the CFStringRef were modified", label);
}

//  An output buffer smaller than sizeof(CFStringRef) must be rejected before
//  the eight-byte string pointer is written.
static void check_resource_bundle_rejected(const char* label, UInt32 requestBytes)
{
    CFStringRef buffer[2];
    memset(buffer, 0xEE, sizeof(buffer));
    UInt32 outSize = 0;
    OSStatus status = get_plugin_property_data(kAudioPlugInPropertyResourceBundle, 0, NULL, requestBytes, &outSize, buffer);
    CHECK_DEBUG(status == kAudioHardwareBadPropertySizeError, "%s: status %d, expected %d",
                label, (int)status, (int)kAudioHardwareBadPropertySizeError);
    CHECK_DEBUG(bytes_are_all(buffer, 0, (UInt32)sizeof(buffer), 0xEE),
                "%s: wrote to the %u-byte output buffer on error", label, (unsigned)requestBytes);
}

//  Plug-in OwnedObjects fills an AudioObjectID list clipped to the caller's
//  buffer. Verify the returned bytes, every ID, and that nothing past the
//  returned list is modified.
static void check_plugin_owned_objects(const char* label, UInt32 providedBytes, UInt32 expectedOutBytes,
                                       const AudioObjectID* expectedIds, UInt32 expectedCount)
{
    AudioObjectPropertyAddress address = make_address(kAudioObjectPropertyOwnedObjects, kAudioObjectPropertyScopeGlobal);
    AudioObjectID ids[8];
    memset(ids, 0xEE, sizeof(ids));
    UInt32 outSize = 0;
    OSStatus status = BlackHole_GetPropertyData(gAudioServerPlugInDriverRef, kObjectID_PlugIn, 0, &address,
                                                0, NULL, providedBytes, &outSize, ids);
    CHECK_DEBUG(status == 0, "%s: status %d, expected 0", label, (int)status);
    CHECK_DEBUG(outSize == expectedOutBytes, "%s: outDataSize %u, expected %u",
                label, (unsigned)outSize, (unsigned)expectedOutBytes);
    CHECK_DEBUG(outSize == expectedCount * (UInt32)sizeof(AudioObjectID), "%s: returned %u bytes for %u items",
                label, (unsigned)outSize, (unsigned)expectedCount);
    for (UInt32 i = 0; i < expectedCount; ++i)
    {
        CHECK_DEBUG(ids[i] == expectedIds[i], "%s[%u] is %u, expected %u",
                    label, i, (unsigned)ids[i], (unsigned)expectedIds[i]);
    }
    CHECK_DEBUG(bytes_are_all(ids, expectedCount * (UInt32)sizeof(AudioObjectID), (UInt32)sizeof(ids), 0xEE),
                "%s: bytes after the returned list were modified", label);
}

//  Queries a device ControlList the way a host does: read the reported size,
//  then request exactly that many bytes into a buffer pre-filled with a
//  sentinel. The reported size must cover exactly the expected controls (a
//  larger count would make the host request more entries than the driver
//  fills), the entries must be the expected ones, they must be distinct, and
//  the bytes after the reported size must keep their sentinel (a write past
//  the announced size would mean the driver emits more than it reports).
static void check_control_list(const char* label, AudioObjectID objectID, AudioObjectPropertyScope scope, const AudioObjectID* expected, UInt32 expectedCount)
{
    AudioObjectPropertyAddress address = make_address(kAudioObjectPropertyControlList, scope);

    UInt32 size = 0;
    CHECK(BlackHole_GetPropertyDataSize(gAudioServerPlugInDriverRef, objectID, 0, &address, 0, NULL, &size) == 0);
    CHECK_DEBUG(size == expectedCount * (UInt32)sizeof(AudioObjectID),
                "%s: reported %u bytes (%u items), expected %u bytes (%u items)",
                label, (unsigned)size, (unsigned)(size / sizeof(AudioObjectID)),
                (unsigned)(expectedCount * (UInt32)sizeof(AudioObjectID)), (unsigned)expectedCount);

    AudioObjectID ids[16];
    memset(ids, 0xEE, sizeof(ids));

    //  Never hand the driver a larger buffer size than the array has: a size
    //  above that is already a failure in the assertion above.
    UInt32 request = size < (UInt32)sizeof(ids) ? size : (UInt32)sizeof(ids);
    UInt32 dataSize = request;
    CHECK(BlackHole_GetPropertyData(gAudioServerPlugInDriverRef, objectID, 0, &address, 0, NULL, dataSize, &dataSize, ids) == 0);
    CHECK_DEBUG(dataSize == request, "%s: wrote %u bytes, reported %u bytes", label, (unsigned)dataSize, (unsigned)request);

    UInt32 returned = dataSize / (UInt32)sizeof(AudioObjectID);
    if (returned > 16)
    {
        returned = 16;
    }
    CHECK_DEBUG(returned == expectedCount, "%s: returned %u items, expected %u", label, (unsigned)returned, (unsigned)expectedCount);
    for (UInt32 i = 0; i < expectedCount && i < returned; ++i)
    {
        CHECK_DEBUG(ids[i] == expected[i], "%s[%u] is %u, expected %u", label, i, (unsigned)ids[i], (unsigned)expected[i]);
    }

    for (UInt32 i = 0; i < returned; ++i)
    {
        for (UInt32 j = i + 1; j < returned; ++j)
        {
            CHECK_DEBUG(ids[i] != ids[j], "%s[%u] and %s[%u] are both %u", label, i, label, j, (unsigned)ids[i]);
        }
    }

    bool untouched = true;
    for (UInt32 i = expectedCount * (UInt32)sizeof(AudioObjectID); i < (UInt32)sizeof(ids); ++i)
    {
        untouched = untouched && (((const unsigned char*)ids)[i] == 0xEE);
    }
    CHECK_DEBUG(untouched, "%s: the driver wrote past the reported size", label);
}

static bool all_samples_equal(const Float32* samples, Float32 expected, UInt32 count)
{
    for (UInt32 i = 0; i < count; ++i)
    {
        if (samples[i] != expected)
        {
            return false;
        }
    }
    return true;
}

static AudioStreamBasicDescription make_format(Float64 sampleRate)
{
    AudioStreamBasicDescription format;
    memset(&format, 0, sizeof(format));
    format.mSampleRate = sampleRate;
    format.mFormatID = kAudioFormatLinearPCM;
    format.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    format.mBytesPerPacket = (UInt32)kBytes_Per_Frame;
    format.mFramesPerPacket = 1;
    format.mBytesPerFrame = (UInt32)kBytes_Per_Frame;
    format.mChannelsPerFrame = (UInt32)kNumber_Of_Channels;
    format.mBitsPerChannel = (UInt32)kBits_Per_Channel;
    return format;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

//  Runs first on purpose: it installs the fake host for the whole process, so a
//  sample-rate setter that accepted a removed rate could never reach the
//  asynchronous configuration-change callback with a NULL host.
static void test_initialize_storage(void)
{
    gPlugIn_Host = &kTestHost;

    CHECK(BlackHole_Initialize(gAudioServerPlugInDriverRef, &kTestHost) == 0);

    //  Exactly two storage reads happen during Initialize.
    CHECK(gCopiedKeyCount == 2);

    //  The key order is the discriminating assertion: the first read restores
    //  the "acquired" flag, the second one restores the box name. The flag read
    //  must not be merged into or replaced by the name read.
    CHECK(gCopiedKeyCount >= 1 && cf_string_equals_utf8(gCopiedKeys[0], "box acquired"));
    CHECK(gCopiedKeyCount >= 2 && cf_string_equals_utf8(gCopiedKeys[1], "box name"));

    //  Sanity only: the fake returns a boolean for the flag key, which is why
    //  the assertion above cannot be reduced to "the flag is true".
    CHECK(gBox_Acquired == true);

    //  The box name comes from the string stored under the name key, not from
    //  the fallback name.
    CHECK(gBox_Name != NULL && cf_string_equals_utf8(gBox_Name, "Test Box"));

    AudioObjectPropertyAddress address = make_address(kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal);
    UInt32 size = 0;
    CHECK(BlackHole_GetPropertyDataSize(gAudioServerPlugInDriverRef, kObjectID_Box, 0, &address, 0, NULL, &size) == 0);
    CHECK(size == (UInt32)sizeof(CFStringRef));

    CFStringRef boxName = NULL;
    OSStatus status = BlackHole_GetPropertyData(gAudioServerPlugInDriverRef, kObjectID_Box, 0, &address, 0, NULL, size, &size, &boxName);
    CHECK(status == 0);
    CHECK(cf_string_equals_utf8(boxName, "Test Box"));
    if (boxName != NULL)
    {
        CFRelease(boxName);
    }
}

static void test_identity(void)
{
    CHECK(strcmp(kDriver_Name, "soundcore Work") == 0);
    CHECK(strcmp(kPlugIn_BundleID, "io.github.lionelsy.d3200mic.driver") == 0);
    CHECK(kHas_Driver_Name_Format == false);
    CHECK(kNumber_Of_Channels == 2);
    CHECK(kBits_Per_Channel == 32);
    CHECK(strcmp(kManufacturer_Name, "D3200 Mic") == 0);

    CFStringRef value = NULL;

    CHECK(copy_cfstring_property(kObjectID_Device, kAudioObjectPropertyName, &value));
    CHECK(cf_string_equals_utf8(value, "soundcore Work"));
    if (value != NULL)
    {
        CFRelease(value);
        value = NULL;
    }

    CHECK(copy_cfstring_property(kObjectID_Device, kAudioDevicePropertyDeviceUID, &value));
    CHECK(cf_string_equals_utf8(value, "soundcore Work_UID"));
    if (value != NULL)
    {
        CFRelease(value);
        value = NULL;
    }

    CHECK(copy_cfstring_property(kObjectID_Device2, kAudioObjectPropertyName, &value));
    CHECK(cf_string_equals_utf8(value, "soundcore Work Mirror"));
    if (value != NULL)
    {
        CFRelease(value);
        value = NULL;
    }

    CHECK(copy_cfstring_property(kObjectID_Device2, kAudioDevicePropertyDeviceUID, &value));
    CHECK(cf_string_equals_utf8(value, "soundcore Work_2_UID"));
    if (value != NULL)
    {
        CFRelease(value);
        value = NULL;
    }

    CHECK(copy_cfstring_property(kObjectID_Box, kAudioBoxPropertyBoxUID, &value));
    CHECK(cf_string_equals_utf8(value, "soundcore Work_UID"));
    if (value != NULL)
    {
        CFRelease(value);
        value = NULL;
    }
}

//  The advertised sample-rate list. 8000 Hz and 16000 Hz are not part of the
//  virtual microphone's contract any more; 24000 Hz and above stay selectable
//  and 48000 Hz remains the default.
static const Float64 kExpectedSampleRates[] = {
    24000.0, 44100.0, 48000.0, 88200.0, 96000.0,
    176400.0, 192000.0, 352800.0, 384000.0, 705600.0, 768000.0
};
static const UInt32 kExpectedSampleRateCount = (UInt32)(sizeof(kExpectedSampleRates) / sizeof(kExpectedSampleRates[0]));

static void test_sample_rate_list(void)
{
    CHECK(gDevice_SampleRate == 48000.0);
    CHECK(kDevice_SampleRatesSize == kExpectedSampleRateCount);

    for (UInt32 i = 0; i < kExpectedSampleRateCount; ++i)
    {
        //  Index-only message: reading the array past its advertised size must
        //  not become part of the failure path.
        CHECK_DEBUG(i < kDevice_SampleRatesSize && kDevice_SampleRates[i] == kExpectedSampleRates[i],
                    "advertised sample rate entry %u differs", i);
    }

    //  AvailableNominalSampleRates: one discrete range per rate.
    const UInt32 expectedRangeBytes = kExpectedSampleRateCount * (UInt32)sizeof(AudioValueRange);
    CHECK(read_property_size(kObjectID_Device, kAudioDevicePropertyAvailableNominalSampleRates, kAudioObjectPropertyScopeGlobal) == expectedRangeBytes);

    AudioValueRange ranges[16];
    memset(ranges, 0, sizeof(ranges));
    AudioObjectPropertyAddress address = make_address(kAudioDevicePropertyAvailableNominalSampleRates, kAudioObjectPropertyScopeGlobal);
    UInt32 dataSize = expectedRangeBytes;
    CHECK(BlackHole_GetPropertyData(gAudioServerPlugInDriverRef, kObjectID_Device, 0, &address, 0, NULL, dataSize, &dataSize, ranges) == 0);
    CHECK(dataSize == expectedRangeBytes);
    for (UInt32 i = 0; i < kExpectedSampleRateCount; ++i)
    {
        CHECK_DEBUG(ranges[i].mMinimum == kExpectedSampleRates[i] && ranges[i].mMaximum == kExpectedSampleRates[i],
                    "advertised range entry %u differs", i);
    }

    //  The nominal sample rate itself stays 48000 Hz and reports 8 bytes.
    CHECK(read_property_size(kObjectID_Device, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal) == (UInt32)sizeof(Float64));
    Float64 nominalRate = 0.0;
    CHECK(read_f64_property(kObjectID_Device, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, &nominalRate));
    CHECK(nominalRate == 48000.0);
}

static void check_input_stream_formats(AudioObjectPropertySelector selector)
{
    const UInt32 expectedBytes = kExpectedSampleRateCount * (UInt32)sizeof(AudioStreamRangedDescription);
    CHECK(read_property_size(kObjectID_Stream_Input, selector, kAudioObjectPropertyScopeGlobal) == expectedBytes);

    AudioStreamRangedDescription descriptions[16];
    memset(descriptions, 0, sizeof(descriptions));
    AudioObjectPropertyAddress address = make_address(selector, kAudioObjectPropertyScopeGlobal);
    UInt32 dataSize = expectedBytes;
    CHECK(BlackHole_GetPropertyData(gAudioServerPlugInDriverRef, kObjectID_Stream_Input, 0, &address, 0, NULL, dataSize, &dataSize, descriptions) == 0);
    CHECK(dataSize == expectedBytes);
    for (UInt32 i = 0; i < kExpectedSampleRateCount; ++i)
    {
        CHECK_DEBUG(descriptions[i].mFormat.mSampleRate == kExpectedSampleRates[i]
                        && descriptions[i].mSampleRateRange.mMinimum == kExpectedSampleRates[i]
                        && descriptions[i].mSampleRateRange.mMaximum == kExpectedSampleRates[i]
                        && descriptions[i].mFormat.mChannelsPerFrame == (UInt32)kNumber_Of_Channels
                        && descriptions[i].mFormat.mBitsPerChannel == (UInt32)kBits_Per_Channel,
                    "input stream format entry %u differs", i);
    }
}

static void test_input_stream_format_list(void)
{
    check_input_stream_formats(kAudioStreamPropertyAvailableVirtualFormats);
    check_input_stream_formats(kAudioStreamPropertyAvailablePhysicalFormats);
}

//  Removed rates must be rejected by both the device setter and the stream
//  setter, without touching the pending rate or the changed-property count.
//  22050 Hz was never advertised and exercises the same validation path.
static void check_rate_rejected_by_device_setter(Float64 rate)
{
    AudioObjectPropertyAddress address = make_address(kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal);
    Float64 request = rate;
    UInt32 changed = 12345; // sentinel: the setter must initialise it to zero
    AudioObjectPropertyAddress changedAddresses[2];
    OSStatus status = BlackHole_SetDevicePropertyData(gAudioServerPlugInDriverRef, kObjectID_Device, 0, &address, 0, NULL, sizeof(request), &request, &changed, changedAddresses);
    CHECK_DEBUG(status == kAudioHardwareIllegalOperationError && changed == 0,
                "nominal sample rate %g was not rejected (status %d, changed %u)", rate, (int)status, changed);
}

static void check_rate_rejected_by_stream_setter(Float64 rate)
{
    AudioObjectPropertyAddress address = make_address(kAudioStreamPropertyPhysicalFormat, kAudioObjectPropertyScopeGlobal);
    AudioStreamBasicDescription format = make_format(rate);
    UInt32 changed = 12345;
    AudioObjectPropertyAddress changedAddresses[2];
    OSStatus status = BlackHole_SetStreamPropertyData(gAudioServerPlugInDriverRef, kObjectID_Stream_Input, 0, &address, 0, NULL, sizeof(format), &format, &changed, changedAddresses);
    CHECK_DEBUG(status == kAudioHardwareIllegalOperationError && changed == 0,
                "stream sample rate %g was not rejected (status %d, changed %u)", rate, (int)status, changed);
}

static void test_removed_sample_rates(void)
{
    CHECK(is_valid_sample_rate(8000.0) == false);
    CHECK(is_valid_sample_rate(16000.0) == false);
    CHECK(is_valid_sample_rate(22050.0) == false);
    CHECK(is_valid_sample_rate(24000.0) == true);
    CHECK(is_valid_sample_rate(44100.0) == true);
    CHECK(is_valid_sample_rate(48000.0) == true);
    CHECK(is_valid_sample_rate(192000.0) == true);

    const Float64 rejectedRates[] = { 8000.0, 16000.0, 22050.0 };
    for (UInt32 i = 0; i < (UInt32)(sizeof(rejectedRates) / sizeof(rejectedRates[0])); ++i)
    {
        check_rate_rejected_by_device_setter(rejectedRates[i]);
        check_rate_rejected_by_stream_setter(rejectedRates[i]);
    }

    //  A rejected rate must not become the pending request either.
    CHECK(gDevice_RequestedSampleRate == 0.0);
}

//  The virtual microphone may not be the default output or the default
//  system-sound output, but it must stay selectable as the default input.
//
//  Both kCanBeDefaultDevice and kCanBeDefaultSystemDevice expand to true, so the
//  returned value alone cannot tell the two macros apart; what these assertions
//  pin is the scope gate: the output scope answers 0, the input scope answers 1,
//  and the global scope does not expose the property at all.
static void check_default_answer(AudioObjectID objectID, AudioObjectPropertySelector selector, AudioObjectPropertyScope scope, UInt32 expected)
{
    AudioObjectPropertyAddress address = make_address(selector, scope);

    CHECK(BlackHole_HasProperty(gAudioServerPlugInDriverRef, objectID, 0, &address));

    UInt32 size = 0;
    CHECK(BlackHole_GetPropertyDataSize(gAudioServerPlugInDriverRef, objectID, 0, &address, 0, NULL, &size) == 0);
    CHECK(size == (UInt32)sizeof(UInt32));

    UInt32 value = 99;
    UInt32 outSize = 0;
    CHECK(BlackHole_GetPropertyData(gAudioServerPlugInDriverRef, objectID, 0, &address, 0, NULL, (UInt32)sizeof(UInt32), &outSize, &value) == 0);
    CHECK(outSize == (UInt32)sizeof(UInt32));
    CHECK(value == expected);
}

static void test_default_device_answers(void)
{
    const AudioObjectID objects[] = { kObjectID_Device, kObjectID_Device2 };
    const AudioObjectPropertySelector selectors[] = {
        kAudioDevicePropertyDeviceCanBeDefaultDevice,
        kAudioDevicePropertyDeviceCanBeDefaultSystemDevice
    };

    for (UInt32 o = 0; o < (UInt32)(sizeof(objects) / sizeof(objects[0])); ++o)
    {
        for (UInt32 s = 0; s < (UInt32)(sizeof(selectors) / sizeof(selectors[0])); ++s)
        {
            check_default_answer(objects[o], selectors[s], kAudioObjectPropertyScopeOutput, 0);
            check_default_answer(objects[o], selectors[s], kAudioObjectPropertyScopeInput, 1);

            AudioObjectPropertyAddress global = make_address(selectors[s], kAudioObjectPropertyScopeGlobal);
            CHECK(BlackHole_HasProperty(gAudioServerPlugInDriverRef, objects[o], 0, &global) == false);
        }
    }
}

static void test_object_lists(void)
{
    AudioObjectID ids[16];

    //  Owned objects: 8 on the global scope (32 bytes), 3 input controls and
    //  streams (12 bytes) and 4 output objects (16 bytes).
    memset(ids, 0, sizeof(ids));
    CHECK(read_property_size(kObjectID_Device, kAudioObjectPropertyOwnedObjects, kAudioObjectPropertyScopeGlobal) == 8 * (UInt32)sizeof(AudioObjectID));
    CHECK(fetch_object_ids(kObjectID_Device, kAudioObjectPropertyOwnedObjects, kAudioObjectPropertyScopeGlobal, 8, ids) == 8);
    {
        const AudioObjectID expected[] = {
            kObjectID_Stream_Input, kObjectID_Volume_Input_Master, kObjectID_Mute_Input_Master,
            kObjectID_Stream_Output, kObjectID_Volume_Output_Master, kObjectID_Mute_Output_Master,
            kObjectID_Pitch_Adjust, kObjectID_ClockSource
        };
        for (UInt32 i = 0; i < 8; ++i)
        {
            check_id_at("owned global", ids, i, expected[i]);
        }
    }

    memset(ids, 0, sizeof(ids));
    CHECK(read_property_size(kObjectID_Device, kAudioObjectPropertyOwnedObjects, kAudioObjectPropertyScopeInput) == 3 * (UInt32)sizeof(AudioObjectID));
    CHECK(fetch_object_ids(kObjectID_Device, kAudioObjectPropertyOwnedObjects, kAudioObjectPropertyScopeInput, 3, ids) == 3);
    {
        const AudioObjectID expected[] = { kObjectID_Stream_Input, kObjectID_Volume_Input_Master, kObjectID_Mute_Input_Master };
        for (UInt32 i = 0; i < 3; ++i)
        {
            check_id_at("owned input", ids, i, expected[i]);
        }
    }

    memset(ids, 0, sizeof(ids));
    CHECK(read_property_size(kObjectID_Device, kAudioObjectPropertyOwnedObjects, kAudioObjectPropertyScopeOutput) == 4 * (UInt32)sizeof(AudioObjectID));
    CHECK(fetch_object_ids(kObjectID_Device, kAudioObjectPropertyOwnedObjects, kAudioObjectPropertyScopeOutput, 4, ids) == 4);
    {
        const AudioObjectID expected[] = {
            kObjectID_Stream_Output, kObjectID_Volume_Output_Master, kObjectID_Mute_Output_Master, kObjectID_Pitch_Adjust
        };
        for (UInt32 i = 0; i < 4; ++i)
        {
            check_id_at("owned output", ids, i, expected[i]);
        }
    }

    //  Streams: one input stream and one output stream on the global scope.
    memset(ids, 0, sizeof(ids));
    CHECK(read_property_size(kObjectID_Device, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeGlobal) == 2 * (UInt32)sizeof(AudioObjectID));
    CHECK(fetch_object_ids(kObjectID_Device, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeGlobal, 2, ids) == 2);
    check_id_at("streams global", ids, 0, kObjectID_Stream_Input);
    check_id_at("streams global", ids, 1, kObjectID_Stream_Output);

    memset(ids, 0, sizeof(ids));
    CHECK(read_property_size(kObjectID_Device, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput) == 1 * (UInt32)sizeof(AudioObjectID));
    CHECK(fetch_object_ids(kObjectID_Device, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput, 1, ids) == 1);
    check_id_at("streams input", ids, 0, kObjectID_Stream_Input);

    memset(ids, 0, sizeof(ids));
    CHECK(read_property_size(kObjectID_Device, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput) == 1 * (UInt32)sizeof(AudioObjectID));
    CHECK(fetch_object_ids(kObjectID_Device, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput, 1, ids) == 1);
    check_id_at("streams output", ids, 0, kObjectID_Stream_Output);

    //  Controls, factory state (pitch control disabled). The reported size and
    //  the returned entries must agree for every scope, the disabled pitch
    //  control must be absent from both, and a scoped query must not return
    //  controls that live in another scope.
    {
        const AudioObjectID global[] = {
            kObjectID_Volume_Input_Master, kObjectID_Mute_Input_Master,
            kObjectID_Volume_Output_Master, kObjectID_Mute_Output_Master,
            kObjectID_ClockSource
        };
        const AudioObjectID input[] = { kObjectID_Volume_Input_Master, kObjectID_Mute_Input_Master };
        const AudioObjectID output[] = { kObjectID_Volume_Output_Master, kObjectID_Mute_Output_Master };

        CHECK(gPitch_Adjust_Enabled == false);
        check_control_list("device controls global", kObjectID_Device, kAudioObjectPropertyScopeGlobal, global, 5);
        check_control_list("device controls input", kObjectID_Device, kAudioObjectPropertyScopeInput, input, 2);
        check_control_list("device controls output", kObjectID_Device, kAudioObjectPropertyScopeOutput, output, 2);

        //  The mirror device has its own object table: four controls, no pitch
        //  control and no clock source. Its fill loop must read that table, not
        //  the primary device's.
        const AudioObjectID mirrorGlobal[] = {
            kObjectID_Volume_Input_Master, kObjectID_Mute_Input_Master,
            kObjectID_Volume_Output_Master, kObjectID_Mute_Output_Master
        };
        check_control_list("mirror controls global", kObjectID_Device2, kAudioObjectPropertyScopeGlobal, mirrorGlobal, 4);
        check_control_list("mirror controls input", kObjectID_Device2, kAudioObjectPropertyScopeInput, input, 2);
        check_control_list("mirror controls output", kObjectID_Device2, kAudioObjectPropertyScopeOutput, output, 2);
    }

    //  Enabling the pitch control grows the control list by exactly that control
    //  in its object-table position, and disabling it again restores the
    //  five-control global list.
    CHECK(BlackHole_PerformDeviceConfigurationChange(gAudioServerPlugInDriverRef, kObjectID_Device, ChangeAction_EnablePitchControl, NULL) == 0);
    CHECK(gPitch_Adjust_Enabled == true);
    {
        const AudioObjectID global[] = {
            kObjectID_Volume_Input_Master, kObjectID_Mute_Input_Master,
            kObjectID_Volume_Output_Master, kObjectID_Mute_Output_Master,
            kObjectID_Pitch_Adjust, kObjectID_ClockSource
        };
        const AudioObjectID output[] = {
            kObjectID_Volume_Output_Master, kObjectID_Mute_Output_Master, kObjectID_Pitch_Adjust
        };
        check_control_list("device controls global (pitch enabled)", kObjectID_Device, kAudioObjectPropertyScopeGlobal, global, 6);
        check_control_list("device controls output (pitch enabled)", kObjectID_Device, kAudioObjectPropertyScopeOutput, output, 3);
    }
    CHECK(BlackHole_PerformDeviceConfigurationChange(gAudioServerPlugInDriverRef, kObjectID_Device, ChangeAction_DisablePitchControl, NULL) == 0);
    CHECK(gPitch_Adjust_Enabled == false);
    {
        const AudioObjectID global[] = {
            kObjectID_Volume_Input_Master, kObjectID_Mute_Input_Master,
            kObjectID_Volume_Output_Master, kObjectID_Mute_Output_Master,
            kObjectID_ClockSource
        };
        check_control_list("device controls global (pitch disabled again)", kObjectID_Device, kAudioObjectPropertyScopeGlobal, global, 5);
    }
}

//  One IO round trip: the ring buffer starts empty, a WriteMix block becomes
//  readable through ReadInput, StopIO releases the ring buffer, and starting IO
//  again yields a cleared buffer. Reading far ahead of the last written sample
//  returns silence and clears the stale ring buffer content.
static void test_io_readback(void)
{
    const UInt32 frameCount = 512;
    const UInt32 ringFloatCount = (UInt32)(kRing_Buffer_Frame_Size * kNumber_Of_Channels);

    CHECK(gRingBuffer == NULL);

    CHECK(BlackHole_StartIO(gAudioServerPlugInDriverRef, kObjectID_Device, 0) == 0);
    CHECK(gRingBuffer != NULL);
    CHECK(gRingBuffer != NULL && all_samples_equal(gRingBuffer, 0.0f, ringFloatCount));

    Float32 writeBuffer[512 * 2];
    for (UInt32 i = 0; i < frameCount * (UInt32)kNumber_Of_Channels; ++i)
    {
        writeBuffer[i] = 0.5f;
    }

    AudioServerPlugInIOCycleInfo cycleInfo;
    memset(&cycleInfo, 0, sizeof(cycleInfo));

    CHECK(BlackHole_DoIOOperation(gAudioServerPlugInDriverRef, kObjectID_Device, kObjectID_Stream_Output, 0,
                                  kAudioServerPlugInIOOperationWriteMix, frameCount, &cycleInfo,
                                  writeBuffer, NULL) == 0);

    Float32 readBuffer[512 * 2];
    memset(readBuffer, 0, sizeof(readBuffer));
    CHECK(BlackHole_DoIOOperation(gAudioServerPlugInDriverRef, kObjectID_Device, kObjectID_Stream_Input, 0,
                                  kAudioServerPlugInIOOperationReadInput, frameCount, &cycleInfo,
                                  readBuffer, NULL) == 0);
    CHECK(all_samples_equal(readBuffer, 0.5f, frameCount * (UInt32)kNumber_Of_Channels));

    //  StopIO releases the ring buffer.
    CHECK(BlackHole_StopIO(gAudioServerPlugInDriverRef, kObjectID_Device, 0) == 0);
    CHECK(gRingBuffer == NULL);

    //  A fresh start allocates a cleared ring buffer.
    CHECK(BlackHole_StartIO(gAudioServerPlugInDriverRef, kObjectID_Device, 0) == 0);
    CHECK(gRingBuffer != NULL);
    CHECK(gRingBuffer != NULL && all_samples_equal(gRingBuffer, 0.0f, ringFloatCount));

    memset(readBuffer, 0, sizeof(readBuffer));
    CHECK(BlackHole_DoIOOperation(gAudioServerPlugInDriverRef, kObjectID_Device, kObjectID_Stream_Input, 0,
                                  kAudioServerPlugInIOOperationReadInput, frameCount, &cycleInfo,
                                  readBuffer, NULL) == 0);
    CHECK(all_samples_equal(readBuffer, 0.0f, frameCount * (UInt32)kNumber_Of_Channels));

    //  Writing again and then reading far ahead of the written block must
    //  return silence and clear the ring buffer instead of replaying stale
    //  samples.
    CHECK(BlackHole_DoIOOperation(gAudioServerPlugInDriverRef, kObjectID_Device, kObjectID_Stream_Output, 0,
                                  kAudioServerPlugInIOOperationWriteMix, frameCount, &cycleInfo,
                                  writeBuffer, NULL) == 0);
    cycleInfo.mInputTime.mSampleTime = 4096.0;
    memset(readBuffer, 0, sizeof(readBuffer));
    CHECK(BlackHole_DoIOOperation(gAudioServerPlugInDriverRef, kObjectID_Device, kObjectID_Stream_Input, 0,
                                  kAudioServerPlugInIOOperationReadInput, frameCount, &cycleInfo,
                                  readBuffer, NULL) == 0);
    CHECK(all_samples_equal(readBuffer, 0.0f, frameCount * (UInt32)kNumber_Of_Channels));
    CHECK(gRingBuffer != NULL && all_samples_equal(gRingBuffer, 0.0f, ringFloatCount));

    CHECK(BlackHole_StopIO(gAudioServerPlugInDriverRef, kObjectID_Device, 0) == 0);
    CHECK(gRingBuffer == NULL);
}

//  Plug-in UID translation takes a CFStringRef in the qualifier. The qualifier
//  must have exactly sizeof(CFStringRef) bytes; the output is one AudioObjectID.
static void test_plugin_uid_translation(void)
{
    CFStringRef boxUid = CFSTR("soundcore Work_UID");
    CFStringRef deviceUid = CFSTR("soundcore Work_UID");
    CFStringRef device2Uid = CFSTR("soundcore Work_2_UID");
    CFStringRef unknownUid = CFSTR("not a soundcore Work UID");

    //  Size queries do not carry the qualifier; they still report the result slot.
    CHECK(read_property_size(kObjectID_PlugIn, kAudioPlugInPropertyTranslateUIDToBox, kAudioObjectPropertyScopeGlobal) == (UInt32)sizeof(AudioObjectID));
    CHECK(read_property_size(kObjectID_PlugIn, kAudioPlugInPropertyTranslateUIDToDevice, kAudioObjectPropertyScopeGlobal) == (UInt32)sizeof(AudioObjectID));

    //  Valid qualifier: UID lookup resolves to the matching object, an unknown
    //  UID answers kAudioObjectUnknown without failing, and only the object ID
    //  slot is written regardless of how large the caller's buffer is.
    check_uid_translation_success("translate box uid (4-byte output)", kAudioPlugInPropertyTranslateUIDToBox, boxUid, kObjectID_Box, (UInt32)sizeof(AudioObjectID));
    check_uid_translation_success("translate unknown box uid (4-byte output)", kAudioPlugInPropertyTranslateUIDToBox, unknownUid, kAudioObjectUnknown, (UInt32)sizeof(AudioObjectID));
    check_uid_translation_success("translate box uid (16-byte output)", kAudioPlugInPropertyTranslateUIDToBox, boxUid, kObjectID_Box, 16);
    check_uid_translation_success("translate unknown box uid (16-byte output)", kAudioPlugInPropertyTranslateUIDToBox, unknownUid, kAudioObjectUnknown, 16);

    check_uid_translation_success("translate device uid (4-byte output)", kAudioPlugInPropertyTranslateUIDToDevice, deviceUid, kObjectID_Device, (UInt32)sizeof(AudioObjectID));
    check_uid_translation_success("translate mirror uid (4-byte output)", kAudioPlugInPropertyTranslateUIDToDevice, device2Uid, kObjectID_Device2, (UInt32)sizeof(AudioObjectID));
    check_uid_translation_success("translate unknown device uid (4-byte output)", kAudioPlugInPropertyTranslateUIDToDevice, unknownUid, kAudioObjectUnknown, (UInt32)sizeof(AudioObjectID));
    check_uid_translation_success("translate device uid (16-byte output)", kAudioPlugInPropertyTranslateUIDToDevice, deviceUid, kObjectID_Device, 16);
    check_uid_translation_success("translate mirror uid (16-byte output)", kAudioPlugInPropertyTranslateUIDToDevice, device2Uid, kObjectID_Device2, 16);
    check_uid_translation_success("translate unknown device uid (16-byte output)", kAudioPlugInPropertyTranslateUIDToDevice, unknownUid, kAudioObjectUnknown, 16);

    const AudioObjectPropertySelector selectors[2] = {
        kAudioPlugInPropertyTranslateUIDToBox,
        kAudioPlugInPropertyTranslateUIDToDevice
    };

    //  Wrong qualifier lengths around the CFStringRef size: none of them may
    //  reach the dereference, and none of them may write the output buffer.
    const UInt32 wrongQualifierSizes[] = {
        0,
        1,
        (UInt32)sizeof(AudioObjectID),
        (UInt32)sizeof(CFStringRef) - 1,
        (UInt32)sizeof(CFStringRef) + 1,
        16
    };
    for (UInt32 s = 0; s < (UInt32)(sizeof(selectors) / sizeof(selectors[0])); ++s)
    {
        for (UInt32 q = 0; q < (UInt32)(sizeof(wrongQualifierSizes) / sizeof(wrongQualifierSizes[0])); ++q)
        {
            char label[128];
            snprintf(label, sizeof(label), "uid translation selector %u with qualifier size %u",
                     (unsigned)selectors[s], (unsigned)wrongQualifierSizes[q]);
            check_uid_translation_rejected(label, selectors[s], wrongQualifierSizes[q], &boxUid);
        }

        check_uid_translation_rejected("uid translation with NULL qualifier and 0 size", selectors[s], 0, NULL);
        check_uid_translation_rejected("uid translation with NULL qualifier and full size", selectors[s], (UInt32)sizeof(CFStringRef), NULL);

        const UInt32 smallOutputSizes[] = { 0, 1, 3 };
        for (UInt32 o = 0; o < (UInt32)(sizeof(smallOutputSizes) / sizeof(smallOutputSizes[0])); ++o)
        {
            char label[128];
            snprintf(label, sizeof(label), "uid translation selector %u with %u-byte output",
                     (unsigned)selectors[s], (unsigned)smallOutputSizes[o]);
            check_uid_translation_small_output(label, selectors[s], boxUid, smallOutputSizes[o]);
        }
    }
}

//  The resource bundle property returns one CFStringRef (the empty string
//  means the plug-in bundle itself). Its size and its buffer check both have to
//  describe a CFStringRef, not an AudioObjectID.
static void test_plugin_resource_bundle(void)
{
    CHECK(read_property_size(kObjectID_PlugIn, kAudioPlugInPropertyResourceBundle, kAudioObjectPropertyScopeGlobal) == (UInt32)sizeof(CFStringRef));

    check_resource_bundle_rejected("resource bundle with 0-byte output", 0);
    check_resource_bundle_rejected("resource bundle with 4-byte output", (UInt32)sizeof(AudioObjectID));
    check_resource_bundle_rejected("resource bundle with 7-byte output", (UInt32)sizeof(CFStringRef) - 1);

    check_resource_bundle_success("resource bundle with 8-byte output", (UInt32)sizeof(CFStringRef));
    check_resource_bundle_success("resource bundle with 16-byte output", 16);
}

//  Plug-in OwnedObjects exposes the box and, once the box is acquired, the
//  primary device. The list must contain box first, device second, and stay
//  inside the buffer the caller provides.
static void test_plugin_owned_objects(void)
{
    const AudioObjectID both[] = { kObjectID_Box, kObjectID_Device };
    const AudioObjectID boxOnly[] = { kObjectID_Box };

    CHECK(gBox_Acquired == true);
    CHECK(read_property_size(kObjectID_PlugIn, kAudioObjectPropertyOwnedObjects, kAudioObjectPropertyScopeGlobal) == 2 * (UInt32)sizeof(AudioObjectID));

    check_plugin_owned_objects("plugin owned (box acquired, 8 bytes)", 8, 2 * (UInt32)sizeof(AudioObjectID), both, 2);
    check_plugin_owned_objects("plugin owned (box acquired, 4 bytes)", 4, (UInt32)sizeof(AudioObjectID), boxOnly, 1);
    check_plugin_owned_objects("plugin owned (box acquired, 5 bytes)", 5, (UInt32)sizeof(AudioObjectID), boxOnly, 1);
    check_plugin_owned_objects("plugin owned (box acquired, 6 bytes)", 6, (UInt32)sizeof(AudioObjectID), boxOnly, 1);
    check_plugin_owned_objects("plugin owned (box acquired, 7 bytes)", 7, (UInt32)sizeof(AudioObjectID), boxOnly, 1);
    check_plugin_owned_objects("plugin owned (box acquired, 12 bytes)", 12, 2 * (UInt32)sizeof(AudioObjectID), both, 2);
    check_plugin_owned_objects("plugin owned (box acquired, 16 bytes)", 16, 2 * (UInt32)sizeof(AudioObjectID), both, 2);
    check_plugin_owned_objects("plugin owned (box acquired, 32 bytes)", 32, 2 * (UInt32)sizeof(AudioObjectID), both, 2);
    check_plugin_owned_objects("plugin owned (box acquired, 0 bytes)", 0, 0, both, 0);

    Boolean savedAcquired = gBox_Acquired;
    gBox_Acquired = false;
    CHECK(read_property_size(kObjectID_PlugIn, kAudioObjectPropertyOwnedObjects, kAudioObjectPropertyScopeGlobal) == (UInt32)sizeof(AudioObjectID));
    check_plugin_owned_objects("plugin owned (box not acquired, 4 bytes)", 4, (UInt32)sizeof(AudioObjectID), boxOnly, 1);
    check_plugin_owned_objects("plugin owned (box not acquired, 8 bytes)", 8, (UInt32)sizeof(AudioObjectID), boxOnly, 1);
    check_plugin_owned_objects("plugin owned (box not acquired, 16 bytes)", 16, (UInt32)sizeof(AudioObjectID), boxOnly, 1);
    check_plugin_owned_objects("plugin owned (box not acquired, 0 bytes)", 0, 0, boxOnly, 0);
    gBox_Acquired = savedAcquired;
    CHECK(gBox_Acquired == true);
}

//  Real undersized buffers rather than oversized backing arrays: the driver
//  must reject the request before reading a short qualifier or writing an
//  eight-byte CFStringRef into a four-byte slot.
static void test_short_qualifier_and_output_buffers(void)
{
    AudioObjectID outIds[4];

    //  Four-byte qualifier buffer offered as a CFStringRef for both UID
    //  translation selectors.
    const AudioObjectPropertySelector selectors[2] = {
        kAudioPlugInPropertyTranslateUIDToBox,
        kAudioPlugInPropertyTranslateUIDToDevice
    };
    for (UInt32 s = 0; s < (UInt32)(sizeof(selectors) / sizeof(selectors[0])); ++s)
    {
        AudioObjectID shortQualifier;
        memset(&shortQualifier, 0x41, sizeof(shortQualifier));
        memset(outIds, 0xEE, sizeof(outIds));
        UInt32 outSize = 0;
        OSStatus status = get_plugin_property_data(selectors[s], (UInt32)sizeof(shortQualifier), &shortQualifier,
                                                   (UInt32)sizeof(AudioObjectID), &outSize, outIds);
        CHECK_DEBUG(status == kAudioHardwareBadPropertySizeError, "short qualifier selector %u: status %d, expected %d",
                    (unsigned)selectors[s], (int)status, (int)kAudioHardwareBadPropertySizeError);
        CHECK_DEBUG(bytes_are_all(outIds, 0, (UInt32)sizeof(outIds), 0xEE),
                    "short qualifier selector %u: wrote to the output buffer on error", (unsigned)selectors[s]);
    }

    //  Four-byte output buffer for the resource bundle property.
    AudioObjectID smallOutput;
    memset(&smallOutput, 0xEE, sizeof(smallOutput));
    UInt32 outSize = 0;
    OSStatus status = get_plugin_property_data(kAudioPlugInPropertyResourceBundle, 0, NULL,
                                               (UInt32)sizeof(smallOutput), &outSize, &smallOutput);
    CHECK_DEBUG(status == kAudioHardwareBadPropertySizeError, "resource bundle with 4-byte buffer: status %d, expected %d",
                (int)status, (int)kAudioHardwareBadPropertySizeError);
    CHECK_DEBUG(bytes_are_all(&smallOutput, 0, (UInt32)sizeof(smallOutput), 0xEE),
                "resource bundle with 4-byte buffer: wrote to the output buffer on error");
}

int main(int argc, const char * argv[])
{
#pragma unused(argc, argv)

    //  Order matters: the first test installs the fake host and runs
    //  Initialize() before anything can reach a host callback.
    test_initialize_storage();
    test_plugin_uid_translation();
    test_plugin_resource_bundle();
    test_plugin_owned_objects();
    test_identity();
    test_sample_rate_list();
    test_input_stream_format_list();
    test_removed_sample_rates();
    test_default_device_answers();
    test_object_lists();
    test_io_readback();
    test_short_qualifier_and_output_buffers();

    CHECK(gChecks == kExpectedChecks);

    printf("%s: %d checks, %d failure(s)\n", gFailures == 0 ? "PASS" : "FAIL", gChecks, gFailures);
    return gFailures == 0 ? 0 : 1;
}
