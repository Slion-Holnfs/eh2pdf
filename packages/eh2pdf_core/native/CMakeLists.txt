cmake_minimum_required(VERSION 3.22)
project(ehviewer_tls LANGUAGES C CXX)
include(avif.cmake)
include("${EH_DEPS_ROOT}/cmake/EchHttpDeps.cmake")
add_library(ehviewer_tls SHARED ehviewer_tls.cc)
target_compile_features(ehviewer_tls PRIVATE cxx_std_17)
target_include_directories(ehviewer_tls PRIVATE "${EH_OUT}")
target_link_libraries(ehviewer_tls PRIVATE EchHttp::ssl)
set_target_properties(ehviewer_tls PROPERTIES
  NO_SYSTEM_FROM_IMPORTED ON CXX_VISIBILITY_PRESET hidden VISIBILITY_INLINES_HIDDEN ON
  LIBRARY_OUTPUT_DIRECTORY "${EH_OUT}" RUNTIME_OUTPUT_DIRECTORY "${EH_OUT}"
  RUNTIME_OUTPUT_DIRECTORY_RELEASE "${EH_OUT}")
if(ANDROID)
  target_link_options(ehviewer_tls PRIVATE "-Wl,-z,max-page-size=16384" "-Wl,--exclude-libs,ALL")
elseif(UNIX AND NOT APPLE)
  target_link_options(ehviewer_tls PRIVATE "-Wl,--exclude-libs,ALL")
endif()

# Export the Dart ABI and link the Rust engine through its generated C header.
add_library(eh2pdf_pdf SHARED rust_pdf/ffi.cc rust_pdf/cipher.cc rust_pdf/vault.cc)
target_compile_features(eh2pdf_pdf PRIVATE cxx_std_17)
target_link_libraries(eh2pdf_pdf PRIVATE "${EH_RUST_PDF}")
set_target_properties(eh2pdf_pdf PROPERTIES
  CXX_VISIBILITY_PRESET hidden VISIBILITY_INLINES_HIDDEN ON
  LIBRARY_OUTPUT_DIRECTORY "${EH_OUT}" RUNTIME_OUTPUT_DIRECTORY "${EH_OUT}"
  RUNTIME_OUTPUT_DIRECTORY_RELEASE "${EH_OUT}"
  MSVC_RUNTIME_LIBRARY MultiThreadedDLL)
if(ANDROID)
  target_link_libraries(eh2pdf_pdf PRIVATE log dl m)
  target_link_options(eh2pdf_pdf PRIVATE "-Wl,-z,max-page-size=16384" "-Wl,--exclude-libs,ALL")
elseif(WIN32)
  target_link_libraries(eh2pdf_pdf PRIVATE bcrypt advapi32 legacy_stdio_definitions
    kernel32 ntdll userenv ws2_32 dbghelp synchronization)
elseif(APPLE)
  target_link_libraries(eh2pdf_pdf PRIVATE "-framework Security" "-framework CoreFoundation")
else()
  target_link_libraries(eh2pdf_pdf PRIVATE pthread dl m)
  target_link_options(eh2pdf_pdf PRIVATE "-Wl,--exclude-libs,ALL" "$<$<CONFIG:Release>:-Wl,--gc-sections,--strip-all>")
  # The small C++ ABI shims use only the exception runtime. Link its used
  # members into the engine so opening a small CBZ need not fault in libstdc++.
  if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
    include(CheckLinkerFlag)
    check_linker_flag(CXX "-static-libstdc++" EH_STATIC_CXX_RUNTIME)
    if(EH_STATIC_CXX_RUNTIME)
      target_link_options(eh2pdf_pdf PRIVATE -static-libstdc++)
    endif()
  endif()
endif()

# Dart registers the finalizer before each native operation. The Rust static
# library owns the network state and the C bridge exports the checked Dart ABI.
add_library(eh2pdf_http SHARED rust_http/bridge.c)
target_compile_features(eh2pdf_http PRIVATE c_std_11)
target_include_directories(eh2pdf_http PRIVATE "${EH_DART_INCLUDE}")
target_link_libraries(eh2pdf_http PRIVATE "${EH_RUST_HTTP}")
set_target_properties(eh2pdf_http PROPERTIES
  C_VISIBILITY_PRESET hidden
  LIBRARY_OUTPUT_DIRECTORY "${EH_OUT}" RUNTIME_OUTPUT_DIRECTORY "${EH_OUT}"
  RUNTIME_OUTPUT_DIRECTORY_RELEASE "${EH_OUT}" MSVC_RUNTIME_LIBRARY MultiThreadedDLL)
if(ANDROID)
  target_link_libraries(eh2pdf_http PRIVATE log android dl m)
  target_link_options(eh2pdf_http PRIVATE "-Wl,-z,max-page-size=16384,--exclude-libs,ALL")
elseif(WIN32)
  target_link_libraries(eh2pdf_http PRIVATE bcrypt advapi32 crypt32 ncrypt secur32
    iphlpapi kernel32 ntdll userenv ws2_32 dbghelp synchronization legacy_stdio_definitions)
elseif(APPLE)
  target_link_libraries(eh2pdf_http PRIVATE "-framework Security" "-framework CoreFoundation"
    "-framework SystemConfiguration" resolv)
else()
  target_link_libraries(eh2pdf_http PRIVATE pthread dl m)
  target_link_options(eh2pdf_http PRIVATE "-Wl,--no-undefined,--exclude-libs,ALL"
    "$<$<CONFIG:Release>:-Wl,--gc-sections,--strip-all>")
endif()

# API 23 added loader support for packed Android relocations (APS2).
if(ANDROID AND (ANDROID_NATIVE_API_LEVEL GREATER_EQUAL 23 OR CMAKE_SYSTEM_VERSION VERSION_GREATER_EQUAL 23))
  foreach(engine ehviewer_tls eh2pdf_avif eh2pdf_pdf eh2pdf_http)
    target_link_options(${engine} PRIVATE "-Wl,--pack-dyn-relocs=android")
  endforeach()
endif()
