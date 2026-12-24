cmake_minimum_required(VERSION 3.20)
project(NppTranslator VERSION 1.0.0 LANGUAGES CXX OBJCXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_OBJCXX_STANDARD 17)
set(CMAKE_CXX_VISIBILITY_PRESET hidden)
set(CMAKE_OSX_DEPLOYMENT_TARGET "11.0")
set(CMAKE_OSX_ARCHITECTURES "arm64;x86_64")
if(NOT CMAKE_BUILD_TYPE)
    set(CMAKE_BUILD_TYPE Release CACHE STRING "" FORCE)
endif()

# Host plugin interface + Scintilla (read-only; NO host changes)
set(NPP_MACOS_DIR      "${CMAKE_SOURCE_DIR}/../../notepad-plus-plus-macos")
set(NPP_PLUGIN_INCLUDE "${NPP_MACOS_DIR}/src")
set(SCINTILLA_INCLUDE  "${NPP_MACOS_DIR}/scintilla/include")

add_library(NppTranslator SHARED src/NppTranslator.mm)
target_include_directories(NppTranslator PRIVATE ${NPP_PLUGIN_INCLUDE} ${SCINTILLA_INCLUDE})
target_link_libraries(NppTranslator PRIVATE "-framework Cocoa")
target_compile_options(NppTranslator PRIVATE
    -Wall -Wno-unused-parameter -fvisibility=hidden
    $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>)
set_target_properties(NppTranslator PROPERTIES PREFIX "" SUFFIX ".dylib")
target_link_options(NppTranslator PRIVATE "-Wl,-current_version,${PROJECT_VERSION}")

# Install: dylib + toolbar icon PNGs (light/dark pairs probed by the host).
set(PLUGIN_INSTALL_DIR "$ENV{HOME}/Library/Application Support/Nextpad++/plugins/NppTranslator")
install(TARGETS NppTranslator DESTINATION "${PLUGIN_INSTALL_DIR}")
