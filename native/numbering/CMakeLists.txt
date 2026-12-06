cmake_minimum_required(VERSION 3.31)
project(basstok_numbering LANGUAGES C CXX)

include(FetchContent)
include(ExternalProject)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)
file(READ "${CMAKE_CURRENT_SOURCE_DIR}/dependencies.json" numbering_dependencies)
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS dependencies.json)

function(numbering_source name)
  string(JSON url GET "${numbering_dependencies}" "${name}" url)
  string(JSON sha256 GET "${numbering_dependencies}" "${name}" sha256)
  set(content_name numbering_${name})
  set(patch_command)
  string(JSON patch_name ERROR_VARIABLE patch_error GET "${numbering_dependencies}" "${name}" patch)
  if(patch_error STREQUAL "NOTFOUND")
    set(patch_file "${CMAKE_CURRENT_SOURCE_DIR}/${patch_name}")
    file(SHA256 "${patch_file}" patch_hash)
    string(JSON expected_patch_hash GET "${numbering_dependencies}" "${name}" patch_sha256)
    if(NOT patch_hash STREQUAL expected_patch_hash)
      message(FATAL_ERROR "Numbering source patch does not match the selected pin")
    endif()
    string(APPEND content_name "_${patch_hash}")
    find_program(numbering_patch patch REQUIRED)
    set(patch_command PATCH_COMMAND "${numbering_patch}" --batch --forward --fuzz=0 -p1 -i "${patch_file}")
  endif()
  FetchContent_Declare(${content_name} URL "${url}" URL_HASH "SHA256=${sha256}" ${patch_command}
    SOURCE_SUBDIR download-only EXCLUDE_FROM_ALL)
  FetchContent_MakeAvailable(${content_name})
  set(${name}_source "${${content_name}_SOURCE_DIR}" PARENT_SCOPE)
endfunction()

numbering_source(libphonenumber)
numbering_source(abseil)
numbering_source(protobuf)
string(TOLOWER "${CMAKE_HOST_SYSTEM_NAME}" host_system)
if(CMAKE_HOST_SYSTEM_PROCESSOR MATCHES "^(aarch64|arm64)$")
  set(host_architecture arm64)
elseif(CMAKE_HOST_SYSTEM_PROCESSOR MATCHES "^(x86_64|AMD64)$")
  set(host_architecture x86_64)
else()
  message(FATAL_ERROR "Unsupported host architecture for the pinned numbering tool")
endif()
numbering_source(protoc_${host_system}_${host_architecture})
set(numbering_protoc "${protoc_${host_system}_${host_architecture}_source}/bin/protoc")
file(CHMOD "${numbering_protoc}" PERMISSIONS OWNER_READ OWNER_WRITE OWNER_EXECUTE GROUP_READ GROUP_EXECUTE WORLD_READ WORLD_EXECUTE)

set(ABSL_BUILD_TESTING OFF)
set(ABSL_ENABLE_INSTALL OFF)
set(ABSL_PROPAGATE_CXX_STD ON)
add_subdirectory("${abseil_source}" "${CMAKE_CURRENT_BINARY_DIR}/abseil" EXCLUDE_FROM_ALL)
set(protobuf_BUILD_TESTS OFF)
set(protobuf_BUILD_SHARED_LIBS OFF)
set(protobuf_BUILD_PROTOC_BINARIES OFF)
set(protobuf_BUILD_LIBPROTOBUF OFF)
set(protobuf_BUILD_LIBPROTOC OFF)
set(protobuf_BUILD_LIBUPB OFF)
set(protobuf_INSTALL OFF)
set(protobuf_WITH_ZLIB OFF)
set(protobuf_LOCAL_DEPENDENCIES_ONLY ON)
add_subdirectory("${protobuf_source}" "${CMAKE_CURRENT_BINARY_DIR}/protobuf" EXCLUDE_FROM_ALL)

if(CMAKE_SYSTEM_NAME STREQUAL "iOS")
  numbering_source(icu)
  find_program(numbering_make make REQUIRED)
  set(BASSTOK_ICU_BUILD_JOBS 1 CACHE STRING "Parallel Make jobs for the standalone Apple ICU build")
  if(NOT BASSTOK_ICU_BUILD_JOBS MATCHES "^[1-9][0-9]*$")
    message(FATAL_ERROR "BASSTOK_ICU_BUILD_JOBS must be a positive integer")
  endif()
  set(icu_host_build "${BASSTOK_NUMBERING_HOST_ICU}")
  if(NOT icu_host_build)
    set(icu_host_build "${CMAKE_CURRENT_BINARY_DIR}/icu-host")
  endif()
  ExternalProject_Add(numbering_icu_host SOURCE_DIR "${icu_source}/source"
    BINARY_DIR "${icu_host_build}"
    CONFIGURE_COMMAND "${CMAKE_COMMAND}" -E env CC=clang CXX=clang++
      "${icu_source}/source/configure" --disable-shared --enable-static
      --disable-tests --disable-samples "--prefix=${icu_host_build}/installed"
    BUILD_COMMAND "${numbering_make}" "-j${BASSTOK_ICU_BUILD_JOBS}"
    INSTALL_COMMAND "${numbering_make}" install
    EXCLUDE_FROM_ALL TRUE)
  set(icu_target_build "${CMAKE_CURRENT_BINARY_DIR}/icu-target")
  set(icu_install "${icu_target_build}/installed")
  if(CMAKE_OSX_SYSROOT MATCHES "[Ss]imulator")
    set(icu_minimum -mios-simulator-version-min=18.0)
  else()
    set(icu_minimum -miphoneos-version-min=18.0)
  endif()
  set(icu_flags "-arch arm64 -isysroot ${CMAKE_OSX_SYSROOT} ${icu_minimum} -fPIC")
  ExternalProject_Add(numbering_icu_target SOURCE_DIR "${icu_source}/source"
    BINARY_DIR "${icu_target_build}" DEPENDS numbering_icu_host
    CONFIGURE_COMMAND "${CMAKE_COMMAND}" -E env CC=clang CXX=clang++
      "CFLAGS=${icu_flags}" "CXXFLAGS=${icu_flags}" "LDFLAGS=${icu_flags}"
      "${icu_source}/source/configure" --host=aarch64-apple-darwin
      "--with-cross-build=${icu_host_build}" --disable-shared --enable-static
      --disable-tests --disable-samples --disable-extras --disable-tools
      "--prefix=${icu_install}"
    BUILD_COMMAND "${numbering_make}" "-j${BASSTOK_ICU_BUILD_JOBS}"
    INSTALL_COMMAND "${numbering_make}" install
    BUILD_BYPRODUCTS "${icu_install}/lib/libicui18n.a" "${icu_install}/lib/libicuuc.a" "${icu_install}/lib/libicudata.a"
    EXCLUDE_FROM_ALL TRUE)
  foreach(component IN ITEMS i18n uc data)
    add_library(numbering_icu_${component} STATIC IMPORTED)
    set_target_properties(numbering_icu_${component} PROPERTIES IMPORTED_LOCATION "${icu_install}/lib/libicu${component}.a")
    add_dependencies(numbering_icu_${component} numbering_icu_target)
  endforeach()
  set(numbering_icu_libraries numbering_icu_i18n numbering_icu_uc numbering_icu_data)
  set(numbering_icu_headers "${icu_source}/source/common" "${icu_source}/source/i18n")
else()
  find_package(ICU 74 COMPONENTS uc i18n REQUIRED)
  set(numbering_icu_libraries ICU::i18n ICU::uc)
  set(numbering_icu_headers "${ICU_INCLUDE_DIRS}")
endif()

set(numbering_generated "${CMAKE_CURRENT_BINARY_DIR}/generated/phonenumbers")
file(MAKE_DIRECTORY "${numbering_generated}")
find_package(Python3 3.10 COMPONENTS Interpreter REQUIRED)
file(GLOB numbering_metadata_inputs CONFIGURE_DEPENDS
  "${libphonenumber_source}/resources/geocoding/en/*.txt"
  "${libphonenumber_source}/resources/carrier/en/*.txt")
set(numbering_metadata_source "${CMAKE_CURRENT_BINARY_DIR}/generated/metadata_tables.cpp")
set(numbering_metadata_receipt "${CMAKE_CURRENT_BINARY_DIR}/generated/metadata.json")
add_custom_command(OUTPUT "${numbering_metadata_source}" "${numbering_metadata_receipt}"
  COMMAND "${Python3_EXECUTABLE}" "${CMAKE_CURRENT_SOURCE_DIR}/generate_metadata.py"
    --resources "${libphonenumber_source}/resources"
    --output "${numbering_metadata_source}" --receipt "${numbering_metadata_receipt}"
  DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/generate_metadata.py"
    "${CMAKE_CURRENT_SOURCE_DIR}/dependencies.json" ${numbering_metadata_inputs}
  VERBATIM)
add_custom_command(OUTPUT "${numbering_generated}/phonenumber.pb.cc" "${numbering_generated}/phonenumber.pb.h"
    "${numbering_generated}/phonemetadata.pb.cc" "${numbering_generated}/phonemetadata.pb.h"
  COMMAND "${numbering_protoc}" "--cpp_out=${numbering_generated}"
    "--proto_path=${libphonenumber_source}/resources" phonenumber.proto phonemetadata.proto
  DEPENDS "${libphonenumber_source}/resources/phonenumber.proto" "${libphonenumber_source}/resources/phonemetadata.proto")
set(numbering_upstream_sources
  asyoutypeformatter.cc base/strings/string_piece.cc default_logger.cc logger.cc
  phonenumber.cc phonenumberutil.cc regex_based_matcher.cc regexp_cache.cc
  regexp_adapter_icu.cc string_byte_sink.cc stringutil.cc unicodestring.cc
  utf/rune.c utf/unicodetext.cc utf/unilib.cc metadata.cc)
list(TRANSFORM numbering_upstream_sources PREPEND "${libphonenumber_source}/cpp/src/phonenumbers/")
add_library(basstok_numbering STATIC numbering.cpp "${numbering_metadata_source}" ${numbering_upstream_sources}
  "${numbering_generated}/phonenumber.pb.cc" "${numbering_generated}/phonemetadata.pb.cc")
target_include_directories(basstok_numbering PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}"
  PRIVATE "${libphonenumber_source}/cpp/src" "${CMAKE_CURRENT_BINARY_DIR}/generated" ${numbering_icu_headers})
target_compile_definitions(basstok_numbering PRIVATE I18N_PHONENUMBERS_USE_STDMUTEX
  I18N_PHONENUMBERS_USE_ICU_REGEXP U_STATIC_IMPLEMENTATION)
target_link_libraries(basstok_numbering PRIVATE protobuf::libprotobuf-lite utf8_validity absl::strings ${numbering_icu_libraries})
if(CMAKE_SYSTEM_NAME STREQUAL "iOS")
  add_dependencies(basstok_numbering numbering_icu_target)
endif()

install(FILES "${libphonenumber_source}/LICENSE" DESTINATION share/doc/basstok RENAME libphonenumber-copyright)
install(FILES "${libphonenumber_source}/LICENSE.Chromium" DESTINATION share/doc/basstok RENAME libphonenumber-chromium-copyright)
install(FILES "${protobuf_source}/LICENSE" DESTINATION share/doc/basstok RENAME protobuf-copyright)
install(FILES "${protobuf_source}/third_party/utf8_range/LICENSE" DESTINATION share/doc/basstok RENAME utf8-range-copyright)
install(FILES "${abseil_source}/LICENSE" DESTINATION share/doc/basstok RENAME abseil-copyright)
install(FILES "${CMAKE_CURRENT_SOURCE_DIR}/abseil-gcc-ubsan.patch" DESTINATION share/doc/basstok)
install(FILES "${CMAKE_CURRENT_SOURCE_DIR}/libphonenumber-empty-append.patch" DESTINATION share/doc/basstok)
install(FILES "${CMAKE_CURRENT_SOURCE_DIR}/README.md" DESTINATION share/doc/basstok RENAME numbering-metadata.txt)

if(CMAKE_SOURCE_DIR STREQUAL CMAKE_CURRENT_SOURCE_DIR AND NOT CMAKE_CROSSCOMPILING)
  add_executable(basstok_numbering_test numbering_test.cpp)
  target_link_libraries(basstok_numbering_test PRIVATE basstok_numbering)
  enable_testing()
  add_test(NAME basstok_numbering_test COMMAND basstok_numbering_test)
endif()
