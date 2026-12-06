#pragma once

#include <cstddef>
#include <cstdint>

namespace basstok::numbering {

// Generated from the same hash-pinned upstream archive as PhoneNumberUtil.
// Numeric prefixes have no leading zero. Labels are NUL-terminated UTF-8 in
// one immutable deduplicated pool; empty labels can suppress a broader prefix.
struct PrefixTable {
  const std::uint32_t* prefixes;
  const std::uint32_t* labels;
  std::size_t size;
};

extern const char descriptions[];
extern const PrefixTable areas;
extern const PrefixTable carriers;

}
