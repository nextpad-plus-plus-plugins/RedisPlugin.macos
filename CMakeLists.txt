cmake_minimum_required(VERSION 3.20)
project(RedisPlugin VERSION 1.0.0 LANGUAGES CXX OBJCXX)
set(CMAKE_CXX_STANDARD 17)
set(CMAKE_OBJCXX_STANDARD 17)
set(CMAKE_CXX_VISIBILITY_PRESET hidden)
set(CMAKE_OSX_DEPLOYMENT_TARGET "11.0")
set(CMAKE_OSX_ARCHITECTURES "arm64;x86_64")

set(NPP_MACOS_DIR "${CMAKE_SOURCE_DIR}/../../notepad-plus-plus-macos")
set(SCINTILLA_INCLUDE "${NPP_MACOS_DIR}/scintilla/include")
set(NPP_PLUGIN_INCLUDE "${NPP_MACOS_DIR}/src")

add_library(RedisPlugin SHARED
    src/PluginEntry.mm
    src/RedisPanel.mm
    src/RespClient.cpp
)
target_include_directories(RedisPlugin PRIVATE
    ${NPP_PLUGIN_INCLUDE}
    ${SCINTILLA_INCLUDE}
    src)
target_link_libraries(RedisPlugin PRIVATE "-framework Cocoa")
target_compile_options(RedisPlugin PRIVATE $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>)
set_target_properties(RedisPlugin PROPERTIES PREFIX "" SUFFIX ".dylib")
# Stamp version into the dylib Mach-O current_version (Plugins Admin reads it).
target_link_options(RedisPlugin PRIVATE "-Wl,-current_version,${PROJECT_VERSION}")
set(PLUGIN_INSTALL_DIR "$ENV{HOME}/Library/Application Support/Nextpad++/plugins/RedisPlugin")
install(TARGETS RedisPlugin DESTINATION "${PLUGIN_INSTALL_DIR}")

# RESP client unit tests (host-arch only, not part of the plugin)
add_executable(resp_test EXCLUDE_FROM_ALL
    test/resp_test.cpp
    src/RespClient.cpp)
target_include_directories(resp_test PRIVATE src)
