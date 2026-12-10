include(FetchContent)
# Declare the archive before libavif requests libaom so both inputs are
# pinned, including on machines that do not have either codec installed.
set(EH_LIBAOM_URL "https://storage.googleapis.com/aom-releases/libaom-3.14.1.tar.gz" CACHE STRING "")
set(EH_LIBAVIF_URL "https://codeload.github.com/AOMediaCodec/libavif/tar.gz/c5240fc79fe5c2407e10afd35f5505ef6333ea49" CACHE STRING "")
FetchContent_Declare(libaom
  URL "${EH_LIBAOM_URL}"
  URL_HASH SHA256=44bf90dbd23e734d50e70a8c41c285193922938bd0d3bc2ee56764d181d55ef5)
FetchContent_Declare(libavif
  URL "${EH_LIBAVIF_URL}"
  URL_HASH SHA256=5e9aa73e43af8021a57d744712ee0bc145267863afb7c9b118723a15dbd4cfbf)
set(BUILD_SHARED_LIBS OFF)
set(AVIF_CODEC_AOM LOCAL CACHE STRING "")
set(AVIF_CODEC_AOM_ENCODE OFF CACHE BOOL "")
set(AVIF_LIBYUV OFF CACHE STRING "")
set(AVIF_LIBSHARPYUV OFF CACHE STRING "")
set(AVIF_BUILD_APPS OFF CACHE BOOL "")
set(AVIF_BUILD_TESTS OFF CACHE BOOL "")
set(CMAKE_POSITION_INDEPENDENT_CODE ON)
if(CMAKE_SYSTEM_PROCESSOR MATCHES "^(x86_64|AMD64|amd64|i.86)$")
  find_program(EH_X86_ASSEMBLER NAMES nasm yasm)
  if(NOT EH_X86_ASSEMBLER)
    set(AOM_TARGET_CPU generic CACHE STRING "")
  endif()
endif()
FetchContent_MakeAvailable(libavif)
add_library(eh2pdf_avif SHARED avif_page.c)
target_link_libraries(eh2pdf_avif PRIVATE avif)
set_target_properties(eh2pdf_avif PROPERTIES C_VISIBILITY_PRESET hidden
  LIBRARY_OUTPUT_DIRECTORY "${EH_OUT}" RUNTIME_OUTPUT_DIRECTORY "${EH_OUT}"
  RUNTIME_OUTPUT_DIRECTORY_RELEASE "${EH_OUT}")
if(ANDROID)
  target_link_options(eh2pdf_avif PRIVATE "-Wl,-z,max-page-size=16384" "-Wl,--exclude-libs,ALL")
endif()
