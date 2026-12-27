#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>

#include <memory>

#include "win32_window.h"
#include "desktop_lyric_bridge.h"
#include "window_features.h"

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;

  // 托盘与任务栏能力。模板生成的类只加这一个成员，便于跟上游对齐。
  std::unique_ptr<WindowFeatures> window_features_;

  // Windows 桌面歌词独立窗口（按需为主引擎注册 pomelo/desktop_lyric）。
  std::unique_ptr<DesktopLyricBridge> desktop_lyric_bridge_;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
