# SPDX-FileCopyrightText: 2026 starsalwaysineyes
# SPDX-License-Identifier: MIT

# Compile one Swift object per slice. This also supports Makefile generators,
# which cannot enable Swift as a CMake project language.
execute_process(COMMAND xcrun --find swiftc OUTPUT_VARIABLE swiftc
  OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
get_filename_component(swift_bin_dir "${swiftc}" DIRECTORY)
set(ble_sdk "${CMAKE_OSX_SYSROOT}")
if(NOT IS_DIRECTORY "${ble_sdk}")
  execute_process(COMMAND xcrun --sdk macosx --show-sdk-path OUTPUT_VARIABLE ble_sdk
    OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
endif()
set(ble_archs ${CMAKE_OSX_ARCHITECTURES})
if(NOT ble_archs)
  set(ble_archs ${CMAKE_SYSTEM_PROCESSOR})
endif()
set(ble_deployment_target "${CMAKE_OSX_DEPLOYMENT_TARGET}")
if(NOT ble_deployment_target)
  set(ble_deployment_target 12.0)
endif()

set(ble_source "${CMAKE_CURRENT_SOURCE_DIR}/BluetoothBridge.swift")
set(ble_objects)
foreach(arch IN LISTS ble_archs)
  set(ble_object "${CMAKE_CURRENT_BINARY_DIR}/BluetoothBridge-${arch}.o")
  add_custom_command(OUTPUT "${ble_object}"
    COMMAND "${swiftc}" -parse-as-library -O -emit-object -sdk "${ble_sdk}"
      -target "${arch}-apple-macosx${ble_deployment_target}" "${ble_source}" -o "${ble_object}"
    DEPENDS "${ble_source}"
    VERBATIM)
  list(APPEND ble_objects "${ble_object}")
endforeach()

list(LENGTH ble_objects ble_count)
if(ble_count GREATER 1)
  set(ble_object "${CMAKE_CURRENT_BINARY_DIR}/BluetoothBridge.o")
  add_custom_command(OUTPUT "${ble_object}"
    COMMAND xcrun lipo -create ${ble_objects} -output "${ble_object}"
    DEPENDS ${ble_objects}
    VERBATIM)
endif()
set_source_files_properties("${ble_object}" PROPERTIES EXTERNAL_OBJECT TRUE)
target_sources(${target} PRIVATE "${ble_object}")
target_link_directories(${target} PRIVATE "${swift_bin_dir}/../lib/swift/macosx" "${ble_sdk}/usr/lib/swift")
