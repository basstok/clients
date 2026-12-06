#pragma once

#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct BasstokPhoneNumber {
  char display[64];
  char region[4];
  bool possible;
  bool valid;
  char calling_prefix[5];
} BasstokPhoneNumber;

typedef struct BasstokPhoneNumberInput {
  char input[65];
  char display[65];
  char e164[17];
  char annotated_display[81];
} BasstokPhoneNumberInput;

typedef enum BasstokPhoneNumberType {
  BASSTOK_PHONE_NUMBER_UNKNOWN,
  BASSTOK_PHONE_NUMBER_FIXED_LINE,
  BASSTOK_PHONE_NUMBER_MOBILE,
  BASSTOK_PHONE_NUMBER_FIXED_OR_MOBILE,
  BASSTOK_PHONE_NUMBER_TOLL_FREE,
  BASSTOK_PHONE_NUMBER_PREMIUM_RATE,
  BASSTOK_PHONE_NUMBER_SHARED_COST,
  BASSTOK_PHONE_NUMBER_VOIP,
  BASSTOK_PHONE_NUMBER_PERSONAL,
  BASSTOK_PHONE_NUMBER_PAGER,
  BASSTOK_PHONE_NUMBER_UNIVERSAL_ACCESS,
  BASSTOK_PHONE_NUMBER_VOICEMAIL
} BasstokPhoneNumberType;

// Public numbering-plan metadata only, never a person's location or current
// provider. Text is English UTF-8; empty fields mean unavailable. This lookup
// accepts only complete, valid, exactly canonical E.164 numbers. It does not
// normalize drafts or establish identity, reachability or permission to dial.
typedef struct BasstokPhoneNumberMetadata {
  BasstokPhoneNumberType type;
  char region[4];
  char area[512];
  char original_carrier[128];
} BasstokPhoneNumberMetadata;

bool basstok_phone_number_syntax(const char* number, size_t size);
bool basstok_phone_number_present(const char* number, size_t size, bool editing,
                                 BasstokPhoneNumber* result);
bool basstok_phone_number_input(const char* value, size_t size,
                               const char* default_region, size_t region_size,
                               BasstokPhoneNumberInput* result);
// Unknown unless the complete number is valid and exactly canonical E.164.
BasstokPhoneNumberType basstok_phone_number_type(const char* number, size_t size);
bool basstok_phone_number_metadata(const char* number, size_t size,
                                  BasstokPhoneNumberMetadata* result);

#ifdef __cplusplus
}
#endif
