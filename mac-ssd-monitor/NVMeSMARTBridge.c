#include "NVMeSMARTBridge.h"

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/storage/IOStorageDeviceCharacteristics.h>
#include <IOKit/storage/IOStorageProtocolCharacteristics.h>
#include <IOKit/storage/nvme/NVMeSMARTLibExternal.h>
#include <libkern/OSByteOrder.h>
#include <stdbool.h>
#include <string.h>

static void trim_trailing_whitespace(char *buffer) {
    size_t len = strlen(buffer);
    while (len > 0) {
        char ch = buffer[len - 1];
        if (ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n') {
            buffer[len - 1] = '\0';
            len -= 1;
        } else {
            break;
        }
    }
}

static void copy_cfstring_value(CFDictionaryRef dict, CFStringRef key, char *outBuf, size_t outBufSize) {
    if (dict == NULL || outBuf == NULL || outBufSize == 0) {
        return;
    }
    outBuf[0] = '\0';
    CFTypeRef value = CFDictionaryGetValue(dict, key);
    if (value != NULL && CFGetTypeID(value) == CFStringGetTypeID()) {
        if (!CFStringGetCString((CFStringRef)value, outBuf, (CFIndex)outBufSize, kCFStringEncodingUTF8)) {
            outBuf[0] = '\0';
        } else {
            trim_trailing_whitespace(outBuf);
        }
    }
}

static bool service_is_internal(io_service_t service) {
    CFTypeRef protocolProp = IORegistryEntryCreateCFProperty(
        service,
        CFSTR(kIOPropertyProtocolCharacteristicsKey),
        kCFAllocatorDefault,
        0
    );
    if (protocolProp == NULL) {
        return false;
    }
    bool isInternal = false;
    if (CFGetTypeID(protocolProp) == CFDictionaryGetTypeID()) {
        CFTypeRef location = CFDictionaryGetValue(
            (CFDictionaryRef)protocolProp,
            CFSTR(kIOPropertyPhysicalInterconnectLocationKey)
        );
        if (location != NULL && CFGetTypeID(location) == CFStringGetTypeID()) {
            isInternal = CFEqual(location, CFSTR(kIOPropertyInternalKey));
        }
    }
    CFRelease(protocolProp);
    return isInternal;
}

static bool service_is_embedded_root(io_service_t service) {
    CFTypeRef rootProp = IORegistryEntryCreateCFProperty(
        service,
        CFSTR("EmbeddedDeviceTypeRoot"),
        kCFAllocatorDefault,
        0
    );
    if (rootProp == NULL) {
        return false;
    }
    bool isRoot = (CFGetTypeID(rootProp) == CFBooleanGetTypeID()) && CFBooleanGetValue((CFBooleanRef)rootProp);
    CFRelease(rootProp);
    return isRoot;
}

static io_service_t find_internal_nvme_service(void) {
    CFMutableDictionaryRef matching = IOServiceMatching("IOService");
    if (matching == NULL) {
        return IO_OBJECT_NULL;
    }
    CFMutableDictionaryRef propMatch = CFDictionaryCreateMutable(
        kCFAllocatorDefault,
        1,
        &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks
    );
    if (propMatch == NULL) {
        CFRelease(matching);
        return IO_OBJECT_NULL;
    }
    CFDictionarySetValue(propMatch, CFSTR(kIOPropertyNVMeSMARTCapableKey), kCFBooleanTrue);
    CFDictionarySetValue(matching, CFSTR(kIOPropertyMatchKey), propMatch);
    CFRelease(propMatch);

    io_iterator_t iterator = IO_OBJECT_NULL;
    kern_return_t kr = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator);
    if (kr != KERN_SUCCESS || iterator == IO_OBJECT_NULL) {
        return IO_OBJECT_NULL;
    }

    io_service_t selected = IO_OBJECT_NULL;
    io_service_t service = IO_OBJECT_NULL;
    while ((service = IOIteratorNext(iterator)) != IO_OBJECT_NULL) {
        if (!service_is_internal(service)) {
            IOObjectRelease(service);
            continue;
        }
        if (service_is_embedded_root(service)) {
            if (selected != IO_OBJECT_NULL) {
                IOObjectRelease(selected);
            }
            selected = service;
            break;
        }
        if (selected == IO_OBJECT_NULL) {
            selected = service;
        } else {
            IOObjectRelease(service);
        }
    }

    IOObjectRelease(iterator);
    return selected;
}

NVMeReadStatus nvme_read_internal_smart(NVMeRawSMARTReading *outReading, int32_t *outIOReturn) {
    if (outReading == NULL) {
        if (outIOReturn != NULL) {
            *outIOReturn = kIOReturnBadArgument;
        }
        return NVMeReadStatusInvalidArgument;
    }
    memset(outReading, 0, sizeof(*outReading));
    if (outIOReturn != NULL) {
        *outIOReturn = kIOReturnSuccess;
    }

    io_service_t service = find_internal_nvme_service();
    if (service == IO_OBJECT_NULL) {
        if (outIOReturn != NULL) {
            *outIOReturn = kIOReturnNotFound;
        }
        return NVMeReadStatusDeviceNotFound;
    }

    NVMeReadStatus status = NVMeReadStatusSuccess;
    IOCFPlugInInterface **plugInInterface = NULL;
    IONVMeSMARTInterface **smartInterface = NULL;
    SInt32 score = 0;

    IOReturn err = IOCreatePlugInInterfaceForService(
        service,
        kIONVMeSMARTUserClientTypeID,
        kIOCFPlugInInterfaceID,
        &plugInInterface,
        &score
    );
    if (err != kIOReturnSuccess || plugInInterface == NULL) {
        if (outIOReturn != NULL) {
            *outIOReturn = err;
        }
        status = NVMeReadStatusPlugInFailed;
        goto cleanup;
    }

    HRESULT hr = (*plugInInterface)->QueryInterface(
        plugInInterface,
        CFUUIDGetUUIDBytes(kIONVMeSMARTInterfaceID),
        (LPVOID *)&smartInterface
    );
    if (hr != S_OK || smartInterface == NULL) {
        if (outIOReturn != NULL) {
            *outIOReturn = (int32_t)hr;
        }
        status = NVMeReadStatusInterfaceFailed;
        goto cleanup;
    }

    NVMeSMARTData smartData;
    memset(&smartData, 0, sizeof(smartData));
    err = (*smartInterface)->SMARTReadData(smartInterface, &smartData);
    if (err != kIOReturnSuccess) {
        if (outIOReturn != NULL) {
            *outIOReturn = err;
        }
        status = NVMeReadStatusSMARTReadFailed;
        goto cleanup;
    }

    CFTypeRef deviceChars = IORegistryEntryCreateCFProperty(
        service,
        CFSTR(kIOPropertyDeviceCharacteristicsKey),
        kCFAllocatorDefault,
        0
    );
    if (deviceChars != NULL) {
        if (CFGetTypeID(deviceChars) == CFDictionaryGetTypeID()) {
            copy_cfstring_value(
                (CFDictionaryRef)deviceChars,
                CFSTR(kIOPropertyProductNameKey),
                outReading->model,
                sizeof(outReading->model)
            );
            copy_cfstring_value(
                (CFDictionaryRef)deviceChars,
                CFSTR(kIOPropertyProductSerialNumberKey),
                outReading->serial,
                sizeof(outReading->serial)
            );
        }
        CFRelease(deviceChars);
    }

    outReading->dataUnitsWrittenLow = OSSwapLittleToHostInt64(smartData.DATA_UNITS_WRITTEN[0]);
    outReading->dataUnitsWrittenHigh = OSSwapLittleToHostInt64(smartData.DATA_UNITS_WRITTEN[1]);
    outReading->mediaErrorsLow = OSSwapLittleToHostInt64(smartData.MEDIA_ERRORS[0]);
    outReading->mediaErrorsHigh = OSSwapLittleToHostInt64(smartData.MEDIA_ERRORS[1]);
    outReading->errorLogEntriesLow = OSSwapLittleToHostInt64(smartData.NUM_ERROR_INFO_LOG_ENTRIES[0]);
    outReading->errorLogEntriesHigh = OSSwapLittleToHostInt64(smartData.NUM_ERROR_INFO_LOG_ENTRIES[1]);
    outReading->powerOnHoursLow = OSSwapLittleToHostInt64(smartData.POWER_ON_HOURS[0]);
    outReading->powerOnHoursHigh = OSSwapLittleToHostInt64(smartData.POWER_ON_HOURS[1]);
    outReading->temperatureKelvin = OSSwapLittleToHostInt16(smartData.TEMPERATURE);
    outReading->criticalWarning = smartData.CRITICAL_WARNING;
    outReading->availableSpare = smartData.AVAILABLE_SPARE;
    outReading->availableSpareThreshold = smartData.AVAILABLE_SPARE_THRESHOLD;
    outReading->percentageUsed = smartData.PERCENTAGE_USED;

cleanup:
    if (smartInterface != NULL) {
        (*smartInterface)->Release(smartInterface);
    }
    if (plugInInterface != NULL) {
        IODestroyPlugInInterface(plugInInterface);
    }
    IOObjectRelease(service);
    return status;
}
