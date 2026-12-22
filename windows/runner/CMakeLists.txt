cmake_minimum_required(VERSION 3.14)
project(runner LANGUAGES CXX)

# Define the application target. To change its name, change BINARY_NAME in the
# top-level CMakeLists.txt, not the value here, or `flutter run` will no longer
# work.
#
# Any new source files that you add to the application should be added here.
add_executable(${BINARY_NAME} WIN32
  "flutter_window.cpp"
  "main.cpp"
  "utils.cpp"
  "win32_window.cpp"
  "window_features.cpp"
  "${FLUTTER_MANAGED_DIR}/generated_plugin_registrant.cc"
  "Runner.rc"
  "runner.exe.manifest"
)

# Apply the standard set of build settings. This can be removed for applications
# that need different build settings.
apply_standard_settings(${BINARY_NAME})

# Add preprocessor definitions for the build version.
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION=\"${FLUTTER_VERSION}\"")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_MAJOR=${FLUTTER_VERSION_MAJOR}")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_MINOR=${FLUTTER_VERSION_MINOR}")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_PATCH=${FLUTTER_VERSION_PATCH}")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_BUILD=${FLUTTER_VERSION_BUILD}")

# Disable Windows macros that collide with C++ standard library functions.
target_compile_definitions(${BINARY_NAME} PRIVATE "NOMINMAX")

# Add dependency libraries and include directories. Add any application-specific
# dependencies here.
target_link_libraries(${BINARY_NAME} PRIVATE flutter flutter_wrapper_app)

# exe 默认线程栈 reserve 提到 8MB（linker 默认 1MB）。worker 由
# _beginthreadex(nullptr, 1MB, ...) 创建，Windows 上该参数默认是「提交大小」，
# reserve 取 PE 头 SizeOfStackReserve——插件 JS 执行与 Dart/FFI 回调共用这根
# 栈，1MB 装不下（详见 packages/quickjs_engine/README.md 的钳制条目）。
# 若实测 Dart 传的是 reserve 语义，则本选项无效、可安全移除。
target_link_options(${BINARY_NAME} PRIVATE "/STACK:8388608")
target_link_libraries(${BINARY_NAME} PRIVATE "dwmapi.lib")
# SetCurrentProcessExplicitAppUserModelID（AUMID，见 main.cpp）在 shell32 里。
# 只加 <shobjidl.h> 头不够，不显式链接会报 LNK2019。
target_link_libraries(${BINARY_NAME} PRIVATE "shell32.lib")
# 任务栏进度条：ITaskbarList3 需要 ole32（CoCreateInstance）与 uuid（CLSID/IID）。
target_link_libraries(${BINARY_NAME} PRIVATE "ole32.lib" "uuid.lib")
target_include_directories(${BINARY_NAME} PRIVATE "${CMAKE_SOURCE_DIR}")

# Run the Flutter tool portions of the build. This must not be removed.
add_dependencies(${BINARY_NAME} flutter_assemble)
