include(FetchContent)

file(READ "${CMAKE_CURRENT_SOURCE_DIR}/dependencies.json" omemo_dependencies)
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS dependencies.json)
string(JSON url GET "${omemo_dependencies}" picomemo url)
string(JSON sha256 GET "${omemo_dependencies}" picomemo sha256)
string(JSON patch_name GET "${omemo_dependencies}" picomemo patch)
string(JSON expected_patch_hash GET "${omemo_dependencies}" picomemo patch_sha256)
set(patch_file "${CMAKE_CURRENT_SOURCE_DIR}/${patch_name}")
file(SHA256 "${patch_file}" patch_hash)
if(NOT patch_hash STREQUAL expected_patch_hash)
  message(FATAL_ERROR "Picomemo patch does not match the selected pin")
endif()
find_program(omemo_patch patch REQUIRED)
FetchContent_Declare(basstok_picomemo_${patch_hash}
  URL "${url}" URL_HASH "SHA256=${sha256}"
  PATCH_COMMAND "${omemo_patch}" --batch --forward --fuzz=0 -p1 -i "${patch_file}"
  SOURCE_SUBDIR download-only EXCLUDE_FROM_ALL)
FetchContent_MakeAvailable(basstok_picomemo_${patch_hash})
set(omemo_source "${basstok_picomemo_${patch_hash}_SOURCE_DIR}")

add_library(basstok_omemo STATIC
  legacy.c
  "${omemo_source}/gen/omemo0.c"
  "${omemo_source}/hacl.c"
  "${omemo_source}/openssl.c")
set_target_properties(basstok_omemo PROPERTIES C_STANDARD 11 C_STANDARD_REQUIRED YES
  POSITION_INDEPENDENT_CODE YES C_VISIBILITY_PRESET hidden)
target_compile_definitions(basstok_omemo PRIVATE OMEMO_EXTERNAL_RANDOM)
target_compile_options(basstok_omemo PRIVATE -Wno-pointer-sign)
target_include_directories(basstok_omemo PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}"
  PRIVATE "${omemo_source}" "${omemo_source}/gen")
if(APPLE)
  target_link_libraries(basstok_omemo PRIVATE OpenSSL::Crypto)
else()
  target_link_libraries(basstok_omemo PRIVATE crypto)
endif()
