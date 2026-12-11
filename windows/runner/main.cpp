#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <shobjidl.h>
#include <windows.h>
#include <shobjidl_core.h>

#include "flutter_window.h"
#include "utils.h"

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  // 应用身份（AUMID）：必须在**创建任何窗口之前**设置。
  //
  // 系统按 AUMID 归类任务栏分组与媒体卡片；不设的话进程用的是 exe 路径
  // 生成的隐式身份，SMTC 卡片与开始菜单/任务栏会对不上（表现为媒体卡片
  // 显示成另一个名字、或固定到开始菜单后媒体控制失效）。
  //
  // 值必须与 `packages/audio_service_win` 里的 `kPomeloAumid` 保持一致。
  ::SetCurrentProcessExplicitAppUserModelID(L"com.pomelo.pomelo");

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1280, 720);
  // 窗口标题：柚子音乐（用 \u 转义，避免源文件编码影响宽字符串）。
  if (!window.Create(L"\u67da\u5b50\u97f3\u4e50", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  return EXIT_SUCCESS;
}
