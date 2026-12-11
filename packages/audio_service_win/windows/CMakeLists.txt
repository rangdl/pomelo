# The Flutter tooling requires that developers have a version of Visual Studio
# installed that includes CMake 3.14 or later. You should not increase this
# version, as doing so will cause the plugin to fail to compile for some
# customers of the plugin.
cmake_minimum_required(VERSION 3.14)

# Project-level configuration.
set(PROJECT_NAME "audio_service_win")
project(${PROJECT_NAME} LANGUAGES CXX)

# Explicitly opt in to modern CMake behaviors to avoid warnings with recent
# versions of CMake.
cmake_policy(VERSION 3.14...3.25)

# This value is used when generating builds using this plugin, so it must
# not be changed
set(PLUGIN_NAME "audio_service_win_plugin")

# Any new source files that you add to the plugin should be added here.
list(APPEND PLUGIN_SOURCES
  "audio_service_win_plugin.cpp"
  "audio_service_win_plugin.h"
  "platform_dispatcher.cpp"
  "platform_dispatcher.h"
  "smtc_session.cpp"
  "smtc_session.h"
)

# Define the plugin library target. Its name must not be changed (see comment
# on PLUGIN_NAME above).
add_library(${PLUGIN_NAME} SHARED
  "include/audio_service_win/audio_service_win_plugin_c_api.h"
  "audio_service_win_plugin_c_api.cpp"
  ${PLUGIN_SOURCES}
)

# Apply a standard set of build settings that are configured in the
# application-level CMakeLists.txt.
#
# Pomelo: **不能直接用 `apply_standard_settings`**。它会给目标加上
# `_HAS_EXCEPTIONS=0`（Flutter 官方模板为了缩小体积关掉异常），而本插件
# 的 SMTC 实现大量依赖 `try/catch` 捕获 `winrt::hresult_error`——
# 在 `_HAS_EXCEPTIONS=0` 下 `try` 会直接触发编译错误。这里手工配一套
# 等价但允许异常的选项。
target_compile_features(${PLUGIN_NAME} PUBLIC cxx_std_20)
# Pomelo: 必须 C++20，不能用 C++17。
#
# MSVC 14.52（VS 18）起，`<experimental/coroutine>` 被移除，包含它就触发
# `error C2338: STL1011`。C++/WinRT 的 `winrt/base.h` 在 C++17 下会去包含
# 那个实验性头（它用 `co_await` 实现 awaiter），于是整个插件编不过。
# 提到 C++20 后 winrt 改用标准 `<coroutine>`，不再碰实验性头。
#
# 本插件源码本身**不用协程**（异步全部走 `IAsyncOperation.Completed` 回调），
# 所以升级标准不改变任何运行时行为。
#
# /W4 + /WX：保持与官方插件一致，但排除 4100（未引用形参，winrt 回调常见）。
# 同时关掉 4244/4267 两类窄化警告——winrt 的 TimeSpan/chrono 互转在
# /W4 下会大量触发，逐处 static_cast 反而降低可读性。
target_compile_options(${PLUGIN_NAME} PRIVATE
  /W4 /WX /wd"4100" /wd"4244" /wd"4267" /EHsc)
target_compile_definitions(${PLUGIN_NAME} PRIVATE "$<$<CONFIG:Debug>:_DEBUG>")

# Symbols are hidden by default to reduce the chance of accidental conflicts
# between plugins. This should not be removed; any symbols that should be
# exported should be explicitly exported with the FLUTTER_PLUGIN_EXPORT macro.
set_target_properties(${PLUGIN_NAME} PROPERTIES
  CXX_VISIBILITY_PRESET hidden)
target_compile_definitions(${PLUGIN_NAME} PRIVATE FLUTTER_PLUGIN_IMPL)

# Source include directories and library dependencies. Add any plugin-specific
# dependencies here.
target_include_directories(${PLUGIN_NAME} INTERFACE
  "${CMAKE_CURRENT_SOURCE_DIR}/include")
target_link_libraries(${PLUGIN_NAME} PRIVATE flutter flutter_wrapper_plugin windowsapp.lib)

# List of absolute paths to libraries that should be bundled with the plugin.
# This list could contain prebuilt libraries, or libraries created by an
# external build triggered from this build file.
set(audio_service_win_bundled_libraries
  ""
  PARENT_SCOPE
)

# === Tests ===
# These unit tests can be run from a terminal after building the example, or
# from Visual Studio after opening the generated solution file.

# Only enable test builds when building the example (which sets this variable)
# so that plugin clients aren't building the tests.
if (${include_${PROJECT_NAME}_tests})
set(TEST_RUNNER "${PROJECT_NAME}_test")
enable_testing()

# Add the Google Test dependency.
include(FetchContent)
FetchContent_Declare(
  googletest
  URL https://github.com/google/googletest/archive/release-1.11.0.zip
)
# Prevent overriding the parent project's compiler/linker settings
set(gtest_force_shared_crt ON CACHE BOOL "" FORCE)
# Disable install commands for gtest so it doesn't end up in the bundle.
set(INSTALL_GTEST OFF CACHE BOOL "Disable installation of googletest" FORCE)
FetchContent_MakeAvailable(googletest)

# The plugin's C API is not very useful for unit testing, so build the sources
# directly into the test binary rather than using the DLL.
add_executable(${TEST_RUNNER}
  test/audio_service_win_plugin_test.cpp
  ${PLUGIN_SOURCES}
)
# Pomelo: 同插件主体，不能带 _HAS_EXCEPTIONS=0，且同样需要 C++20（见上方说明）。
target_compile_features(${TEST_RUNNER} PUBLIC cxx_std_20)
target_compile_options(${TEST_RUNNER} PRIVATE
  /W4 /WX /wd"4100" /wd"4244" /wd"4267" /EHsc)
target_include_directories(${TEST_RUNNER} PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")
target_link_libraries(${TEST_RUNNER} PRIVATE flutter_wrapper_plugin windowsapp.lib)
target_link_libraries(${TEST_RUNNER} PRIVATE gtest_main gmock)
# flutter_wrapper_plugin has link dependencies on the Flutter DLL.
add_custom_command(TARGET ${TEST_RUNNER} POST_BUILD
  COMMAND ${CMAKE_COMMAND} -E copy_if_different
  "${FLUTTER_LIBRARY}" $<TARGET_FILE_DIR:${TEST_RUNNER}>
)

# Enable automatic test discovery.
include(GoogleTest)
gtest_discover_tests(${TEST_RUNNER})
endif()
