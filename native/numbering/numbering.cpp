#include "numbering.h"
#include "metadata_tables.h"

#include <phonenumbers/asyoutypeformatter.h>
#include <phonenumbers/phonenumberutil.h>

#include <algorithm>
#include <cstring>
#include <exception>
#include <list>
#include <memory>
#include <string>
#include <string_view>

namespace {

using i18n::phonenumbers::PhoneNumber;
using i18n::phonenumbers::PhoneNumberUtil;

BasstokPhoneNumberType number_type(PhoneNumberUtil::PhoneNumberType type) {
  switch (type) {
    case PhoneNumberUtil::FIXED_LINE: return BASSTOK_PHONE_NUMBER_FIXED_LINE;
    case PhoneNumberUtil::MOBILE: return BASSTOK_PHONE_NUMBER_MOBILE;
    case PhoneNumberUtil::FIXED_LINE_OR_MOBILE: return BASSTOK_PHONE_NUMBER_FIXED_OR_MOBILE;
    case PhoneNumberUtil::TOLL_FREE: return BASSTOK_PHONE_NUMBER_TOLL_FREE;
    case PhoneNumberUtil::PREMIUM_RATE: return BASSTOK_PHONE_NUMBER_PREMIUM_RATE;
    case PhoneNumberUtil::SHARED_COST: return BASSTOK_PHONE_NUMBER_SHARED_COST;
    case PhoneNumberUtil::VOIP: return BASSTOK_PHONE_NUMBER_VOIP;
    case PhoneNumberUtil::PERSONAL_NUMBER: return BASSTOK_PHONE_NUMBER_PERSONAL;
    case PhoneNumberUtil::PAGER: return BASSTOK_PHONE_NUMBER_PAGER;
    case PhoneNumberUtil::UAN: return BASSTOK_PHONE_NUMBER_UNIVERSAL_ACCESS;
    case PhoneNumberUtil::VOICEMAIL: return BASSTOK_PHONE_NUMBER_VOICEMAIL;
    default: return BASSTOK_PHONE_NUMBER_UNKNOWN;
  }
}

bool international_digits(std::string_view number) {
  return !number.empty() && number.size() <= 16 && number.front() == '+' &&
      std::all_of(number.begin() + 1, number.end(), [](char digit) {
        return digit >= '0' && digit <= '9';
      });
}

bool parse_canonical_number(PhoneNumberUtil& utility, const std::string& input, PhoneNumber& parsed) {
  if (utility.Parse(input, "ZZ", &parsed) != PhoneNumberUtil::NO_PARSING_ERROR ||
      !utility.IsValidNumber(parsed)) return false;
  std::string canonical;
  utility.Format(parsed, PhoneNumberUtil::E164, &canonical);
  return canonical == input;
}

std::string dialing_characters(std::string_view display) {
  std::string digits;
  for (const char character : display) {
    if (character == '+' || (character >= '0' && character <= '9')) digits += character;
  }
  return digits;
}

std::string unambiguous_region(PhoneNumberUtil& utility, std::string_view input,
                               const PhoneNumber* parsed) {
  if (parsed) {
    std::list<std::string> regions;
    utility.GetRegionCodesForCountryCallingCode(parsed->country_code(), &regions);
    std::string exact;
    for (const auto& region : regions) {
      if (region.size() != 2 || region == "ZZ" || !utility.IsValidNumberForRegion(*parsed, region)) continue;
      if (!exact.empty()) return {};
      exact = region;
    }
    if (!exact.empty()) return exact;
  }
  int calling_code = 0;
  for (std::size_t index = 1; index < std::min(input.size(), std::size_t{4}); ++index) {
    calling_code = calling_code * 10 + input[index] - '0';
    std::list<std::string> regions;
    utility.GetRegionCodesForCountryCallingCode(calling_code, &regions);
    if (!regions.empty()) {
      if (regions.size() == 1 && regions.front().size() == 2 && regions.front() != "ZZ")
        return regions.front();
      return {};
    }
  }
  return {};
}

std::string calling_prefix(PhoneNumberUtil& utility, std::string_view input) {
  int code = 0;
  for (std::size_t index = 1; index < std::min(input.size(), std::size_t{4}); ++index) {
    code = code * 10 + input[index] - '0';
    std::list<std::string> regions;
    utility.GetRegionCodesForCountryCallingCode(code, &regions);
    if (!regions.empty()) return "+" + std::to_string(code);
  }
  return {};
}

// At most 15 prefix searches over immutable, build-validated tables. Numeric
// prefixes preserve significant Italian zeros after the country calling code.
std::string_view prefix_description(const basstok::numbering::PrefixTable& table,
                                    std::string_view e164) {
  std::uint64_t prefix = 0;
  for (const char digit : e164.substr(1)) prefix = prefix * 10 + digit - '0';
  while (prefix != 0) {
    const auto end = table.prefixes + table.size;
    const auto found = std::lower_bound(table.prefixes, end, prefix);
    if (found != end && *found == prefix)
      return basstok::numbering::descriptions + table.labels[found - table.prefixes];
    prefix /= 10;
  }
  return {};
}

template <std::size_t Size>
void metadata_text(char (&destination)[Size], std::string_view text) {
  // Omit overlength metadata rather than truncating UTF-8 or a place name.
  if (!text.empty() && text.size() < Size) std::memcpy(destination, text.data(), text.size());
}

}


extern "C" bool basstok_phone_number_syntax(const char* number, std::size_t size) {
  if (!number || size < 3 || size > 16) return false;
  const std::string_view input(number, size);
  return input[1] >= '1' && input[1] <= '9' && international_digits(input);
}

extern "C" bool basstok_phone_number_present(const char* number, std::size_t size,
                                             bool editing, BasstokPhoneNumber* result) {
  if (!result) return false;
  *result = {};
  if (!number || !international_digits(std::string_view(number, size))) return false;
  try {
    const std::string input(number, size);
    auto& utility = *PhoneNumberUtil::GetInstance();
    PhoneNumber parsed;
    const bool parsed_number = utility.Parse(input, "ZZ", &parsed) == PhoneNumberUtil::NO_PARSING_ERROR;
    std::string display = input;
    if (editing) {
      std::unique_ptr<i18n::phonenumbers::AsYouTypeFormatter> formatter(utility.GetAsYouTypeFormatter("ZZ"));
      for (const char digit : input) formatter->InputDigit(static_cast<char32_t>(digit), &display);
    } else if (parsed_number && utility.IsPossibleNumber(parsed)) {
      utility.Format(parsed, PhoneNumberUtil::INTERNATIONAL, &display);
    }
    std::ranges::replace(display, '-', ' ');
    if (display.size() >= sizeof(result->display) || dialing_characters(display) != input) display = input;
    const auto region = unambiguous_region(utility, input, parsed_number ? &parsed : nullptr);
    const auto prefix = calling_prefix(utility, input);
    std::memcpy(result->display, display.c_str(), display.size() + 1);
    std::memcpy(result->region, region.c_str(), region.size() + 1);
    std::memcpy(result->calling_prefix, prefix.c_str(), prefix.size() + 1);
    if (parsed_number) {
      result->possible = utility.IsPossibleNumber(parsed);
      result->valid = utility.IsValidNumber(parsed);
    }
    return true;
  } catch (const std::exception&) {
    *result = {};
    return false;
  }
}

extern "C" BasstokPhoneNumberType basstok_phone_number_type(const char* number, std::size_t size) {
  if (!basstok_phone_number_syntax(number, size)) return BASSTOK_PHONE_NUMBER_UNKNOWN;
  try {
    auto& utility = *PhoneNumberUtil::GetInstance();
    PhoneNumber parsed;
    if (!parse_canonical_number(utility, std::string(number, size), parsed)) return BASSTOK_PHONE_NUMBER_UNKNOWN;
    return number_type(utility.GetNumberType(parsed));
  } catch (const std::exception&) { return BASSTOK_PHONE_NUMBER_UNKNOWN; }
}


extern "C" bool basstok_phone_number_metadata(const char* number, std::size_t size,
                                              BasstokPhoneNumberMetadata* result) {
  if (!result) return false;
  *result = {};
  if (!basstok_phone_number_syntax(number, size)) return false;
  try {
    const std::string input(number, size);
    auto& utility = *PhoneNumberUtil::GetInstance();
    PhoneNumber parsed;
    if (!parse_canonical_number(utility, input, parsed)) return false;
    const auto type = utility.GetNumberType(parsed);
    result->type = number_type(type);
    const auto region = unambiguous_region(utility, input, &parsed);
    // Shared plans with no single valid region and non-geographic services
    // have no country, area or carrier annotation. Type may still be known.
    if (region.empty()) return true;
    metadata_text(result->region, region);
    if ((type == PhoneNumberUtil::FIXED_LINE || type == PhoneNumberUtil::FIXED_LINE_OR_MOBILE) &&
        utility.IsNumberGeographical(type, parsed.country_code()))
      metadata_text(result->area, prefix_description(basstok::numbering::areas, input));
    // Matches upstream PhoneNumberToCarrierMapper's eligible types. Unlike its
    // safe-display method, portability does not suppress ORIGINAL allocation.
    if (type == PhoneNumberUtil::MOBILE || type == PhoneNumberUtil::FIXED_LINE_OR_MOBILE ||
        type == PhoneNumberUtil::PAGER)
      metadata_text(result->original_carrier, prefix_description(basstok::numbering::carriers, input));
    return true;
  } catch (const std::exception&) {
    *result = {};
    return false;
  }
}


extern "C" bool basstok_phone_number_input(const char* value, std::size_t size,
                                           const char* default_region, std::size_t region_size,
                                           BasstokPhoneNumberInput* result) {
  if (!result) return false;
  *result = {};
  if (!value || size > 64 || region_size > 2 || (!default_region && region_size != 0)) return false;
  try {
    std::string input;
    for (const char character : std::string_view(value, size)) {
      if (character == '+' || character == '*' || character == '#' || (character >= '0' && character <= '9'))
        input += character;
      else if (character != ' ' && character != '(' && character != ')' && character != '-' && character != '.')
        return false;
    }
    auto& utility = *PhoneNumberUtil::GetInstance();
    std::string region = "ZZ";
    if (!input.starts_with('+') && region_size != 0) {
      region.assign(default_region, region_size);
      if (region.size() != 2 || !std::ranges::all_of(region, [](char character) {
            return character >= 'A' && character <= 'Z';
          }) || utility.GetCountryCodeForRegion(region) == 0) return false;
    }
    std::string display = input;
    if (!input.empty()) {
      std::unique_ptr<i18n::phonenumbers::AsYouTypeFormatter> formatter(utility.GetAsYouTypeFormatter(region));
      for (const char character : input) formatter->InputDigit(static_cast<char32_t>(character), &display);
    }
    std::ranges::replace(display, '-', ' ');
    if (display.size() >= sizeof(result->display) || dialing_characters(display) != input) display = input;
    PhoneNumber parsed;
    const auto parse_result = utility.ParseAndKeepRawInput(input, region, &parsed);
    const bool parsed_number = parse_result == PhoneNumberUtil::NO_PARSING_ERROR;
    std::string annotated = display;
    const auto international_prefix = input.starts_with('+') ? calling_prefix(utility, input) : std::string{};
    const auto annotation_region = input.starts_with('+')
        ? unambiguous_region(utility, input, parsed_number ? &parsed : nullptr) : region;
    if (!annotation_region.empty() && annotation_region != "ZZ" &&
        parse_result != PhoneNumberUtil::TOO_SHORT_AFTER_IDD &&
        (!parsed_number || parsed.country_code_source() != PhoneNumber::FROM_NUMBER_WITH_IDD)) {
      std::string prefix;
      utility.GetNddPrefixForRegion(annotation_region, true, &prefix);
      const auto national = std::string_view(input).substr(international_prefix.size());
      if (!prefix.empty() && std::ranges::all_of(prefix, [](char character) { return character >= '0' && character <= '9'; }) &&
          national.starts_with(prefix)) {
        std::string grouped = display;
        auto offset = prefix.size();
        if (!international_prefix.empty()) {
          const auto without_prefix = international_prefix + std::string(national.substr(prefix.size()));
          grouped = without_prefix;
          std::unique_ptr<i18n::phonenumbers::AsYouTypeFormatter> formatter(utility.GetAsYouTypeFormatter("ZZ"));
          for (const char character : without_prefix) formatter->InputDigit(static_cast<char32_t>(character), &grouped);
          std::ranges::replace(grouped, '-', ' ');
          if (dialing_characters(grouped) != without_prefix) grouped = without_prefix;
          offset = international_prefix.size();
        }
        const auto remainder = grouped.find_first_not_of(' ', offset);
        annotated = international_prefix;
        if (!annotated.empty()) annotated += " ";
        annotated += "(" + prefix + ")";
        if (remainder != std::string::npos) annotated += " " + grouped.substr(remainder);
      }
    }
    if (annotated.size() >= sizeof(result->annotated_display)) annotated = display;
    std::string e164;
    const auto digits_begin = input.begin() + (input.starts_with('+') ? 1 : 0);
    const bool dialable = digits_begin != input.end() && std::all_of(digits_begin, input.end(), [](char character) {
      return character >= '0' && character <= '9';
    });
    if (dialable && parsed_number && utility.IsValidNumber(parsed)) {
      utility.Format(parsed, PhoneNumberUtil::E164, &e164);
      if (!international_digits(e164)) e164.clear();
    }
    std::memcpy(result->input, input.c_str(), input.size() + 1);
    std::memcpy(result->display, display.c_str(), display.size() + 1);
    std::memcpy(result->e164, e164.c_str(), e164.size() + 1);
    std::memcpy(result->annotated_display, annotated.c_str(), annotated.size() + 1);
    return true;
  } catch (const std::exception&) {
    *result = {};
    return false;
  }
}
