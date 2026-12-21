cmake_minimum_required(VERSION 3.16)
project(pcm2text VERSION 1.0.0 LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

if(APPLE AND NOT CMAKE_OSX_DEPLOYMENT_TARGET)
  set(CMAKE_OSX_DEPLOYMENT_TARGET "12.0" CACHE STRING "Minimum macOS version")
endif()

# Backend selection:
#   stub               offline test backend (no libraries, no weights)
#   transcribe-dlopen  real transcribe.cpp backend loaded from libtranscribe.dylib
#   transcribe-static  real transcribe.cpp backend statically linked from a
#                      transcribe.cpp source install (TRANSCRIBE_LINK_JSON)
set(PCM2TEXT_BACKEND "stub" CACHE STRING "Backend: stub, transcribe-static, transcribe-dlopen")
set_property(CACHE PCM2TEXT_BACKEND PROPERTY STRINGS stub transcribe-static transcribe-dlopen)
set(TRANSCRIBE_INCLUDE_DIR "" CACHE PATH "Directory containing transcribe.h")
set(TRANSCRIBE_LIB_DIR "" CACHE PATH "Directory containing transcribe static libraries")
set(TRANSCRIBE_LINK_JSON "" CACHE FILEPATH "Path to transcribe-link.json written by transcribe.cpp install")

set(PCM2TEXT_COMMON_SOURCES
  src/args.cpp
  src/log.cpp
  src/wav.cpp
  src/vad.cpp
  src/multipart.cpp
  src/http.cpp
  src/server.cpp
  src/main.cpp
)

add_executable(pcm2text ${PCM2TEXT_COMMON_SOURCES})
target_include_directories(pcm2text PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/src")
if(CMAKE_CXX_COMPILER_ID MATCHES "Clang|GNU")
  target_compile_options(pcm2text PRIVATE -Wall -Wextra -Wpedantic)
endif()

if(PCM2TEXT_BACKEND STREQUAL "stub")
  target_sources(pcm2text PRIVATE src/backend_stub.cpp)
  target_compile_definitions(pcm2text PRIVATE PCM2TEXT_BACKEND_STUB=1)
elseif(PCM2TEXT_BACKEND STREQUAL "transcribe-dlopen")
  if(NOT TRANSCRIBE_INCLUDE_DIR OR NOT EXISTS "${TRANSCRIBE_INCLUDE_DIR}/transcribe.h")
    message(FATAL_ERROR "TRANSCRIBE_INCLUDE_DIR must point at the directory containing transcribe.h")
  endif()
  target_sources(pcm2text PRIVATE src/backend_transcribe.cpp)
  target_include_directories(pcm2text PRIVATE "${TRANSCRIBE_INCLUDE_DIR}")
  target_compile_definitions(pcm2text PRIVATE PCM2TEXT_BACKEND_TRANSCRIBE=1 PCM2TEXT_TRANSCRIBE_DLOPEN=1)
  # dlopen/dlsym live in libSystem; the executable links only system libraries.
elseif(PCM2TEXT_BACKEND STREQUAL "transcribe-static")
  if(CMAKE_VERSION VERSION_LESS 3.19)
    message(FATAL_ERROR "PCM2TEXT_BACKEND=transcribe-static needs CMake >= 3.19 for JSON manifest parsing; use transcribe-dlopen or a newer CMake")
  endif()
  if(NOT TRANSCRIBE_LINK_JSON OR NOT EXISTS "${TRANSCRIBE_LINK_JSON}")
    message(FATAL_ERROR "TRANSCRIBE_LINK_JSON must point at transcribe.cpp's transcribe-link.json")
  endif()
  if(NOT TRANSCRIBE_INCLUDE_DIR)
    get_filename_component(_pcm2text_lib_dir "${TRANSCRIBE_LINK_JSON}" DIRECTORY)
    get_filename_component(_pcm2text_inc_dir "${_pcm2text_lib_dir}/../include" ABSOLUTE)
    if(EXISTS "${_pcm2text_inc_dir}/transcribe.h")
      set(TRANSCRIBE_INCLUDE_DIR "${_pcm2text_inc_dir}")
    else()
      message(FATAL_ERROR "TRANSCRIBE_INCLUDE_DIR must point at the directory containing transcribe.h")
    endif()
  endif()
  if(NOT EXISTS "${TRANSCRIBE_INCLUDE_DIR}/transcribe.h")
    message(FATAL_ERROR "transcribe.h not found in ${TRANSCRIBE_INCLUDE_DIR}")
  endif()
  if(NOT TRANSCRIBE_LIB_DIR)
    get_filename_component(TRANSCRIBE_LIB_DIR "${TRANSCRIBE_LINK_JSON}" DIRECTORY)
  endif()

  file(READ "${TRANSCRIBE_LINK_JSON}" _pcm2text_link_json)

  function(pcm2text_json_array out_var key)
    string(JSON _count ERROR_VARIABLE _err LENGTH "${_pcm2text_link_json}" "${key}")
    if(_err)
      set(${out_var} "" PARENT_SCOPE)
      return()
    endif()
    set(_items "")
    if(_count GREATER 0)
      math(EXPR _last "${_count} - 1")
      foreach(_index RANGE 0 ${_last})
        string(JSON _item GET "${_pcm2text_link_json}" "${key}" ${_index})
        list(APPEND _items "${_item}")
      endforeach()
    endif()
    set(${out_var} "${_items}" PARENT_SCOPE)
  endfunction()

  pcm2text_json_array(_pcm2text_libs libraries)
  if(NOT _pcm2text_libs)
    message(FATAL_ERROR "transcribe-link.json lists no libraries: ${TRANSCRIBE_LINK_JSON}")
  endif()
  pcm2text_json_array(_pcm2text_system_libs system_libs)
  pcm2text_json_array(_pcm2text_frameworks frameworks)
  pcm2text_json_array(_pcm2text_link_flags link_flags)

  target_sources(pcm2text PRIVATE src/backend_transcribe.cpp)
  target_include_directories(pcm2text PRIVATE "${TRANSCRIBE_INCLUDE_DIR}")
  target_compile_definitions(pcm2text PRIVATE PCM2TEXT_BACKEND_TRANSCRIBE=1)
  target_link_directories(pcm2text PRIVATE "${TRANSCRIBE_LIB_DIR}")
  target_link_libraries(pcm2text PRIVATE ${_pcm2text_libs})
  foreach(_pcm2text_sys ${_pcm2text_system_libs})
    target_link_libraries(pcm2text PRIVATE "${_pcm2text_sys}")
  endforeach()
  foreach(_pcm2text_fw ${_pcm2text_frameworks})
    unset(_pcm2text_fw_path CACHE)
    unset(_pcm2text_fw_path)
    find_library(_pcm2text_fw_path ${_pcm2text_fw})
    if(_pcm2text_fw_path)
      target_link_libraries(pcm2text PRIVATE "${_pcm2text_fw_path}")
    else()
      target_link_libraries(pcm2text PRIVATE "-framework" "${_pcm2text_fw}")
    endif()
  endforeach()
  if(_pcm2text_link_flags)
    target_link_options(pcm2text PRIVATE ${_pcm2text_link_flags})
  endif()
else()
  message(FATAL_ERROR "unknown PCM2TEXT_BACKEND '${PCM2TEXT_BACKEND}' (use stub, transcribe-static or transcribe-dlopen)")
endif()

install(TARGETS pcm2text RUNTIME DESTINATION bin)

if(PCM2TEXT_BACKEND STREQUAL "stub")
  include(CTest)
  if(BUILD_TESTING)
    find_package(Python3 COMPONENTS Interpreter)
    if(Python3_Interpreter_FOUND)
      add_test(NAME pcm2text-protocol
               COMMAND "${Python3_EXECUTABLE}"
                       "${CMAKE_CURRENT_SOURCE_DIR}/tests/test_engine.py"
                       "$<TARGET_FILE:pcm2text>")
    else()
      message(STATUS "python3 not found; skipping CTest registration (use engine/tests/run.sh)")
    endif()
  endif()
endif()
