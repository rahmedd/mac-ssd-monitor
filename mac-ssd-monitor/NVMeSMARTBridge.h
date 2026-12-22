#ifndef NVME_SMART_BRIDGE_H
#define NVME_SMART_BRIDGE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum NVMeReadStatus {
    NVMeReadStatusSuccess = 0,
    NVMeReadStatusDeviceNotFound = 1,
    NVMeReadStatusPlugInFailed = 2,
    NVMeReadStatusInterfaceFailed = 3,
    NVMeReadStatusSMARTReadFailed = 4,
    NVMeReadStatusInvalidArgument = 5,
} NVMeReadStatus;

typedef struct NVMeRawSMARTReading {
    char model[128];
    char serial[128];
    uint64_t dataUnitsWrittenLow;
    uint64_t dataUnitsWrittenHigh;
    uint64_t mediaErrorsLow;
    uint64_t mediaErrorsHigh;
    uint64_t errorLogEntriesLow;
    uint64_t errorLogEntriesHigh;
    uint64_t powerOnHoursLow;
    uint64_t powerOnHoursHigh;
    uint16_t temperatureKelvin;
    uint8_t criticalWarning;
    uint8_t availableSpare;
    uint8_t availableSpareThreshold;
    uint8_t percentageUsed;
} NVMeRawSMARTReading;

NVMeReadStatus nvme_read_internal_smart(NVMeRawSMARTReading *outReading, int32_t *outIOReturn);

#ifdef __cplusplus
}
#endif

#endif /* NVME_SMART_BRIDGE_H */
