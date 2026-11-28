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
