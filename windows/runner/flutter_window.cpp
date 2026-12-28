#include "flutter_window.h"

#include <optional>

#include "flutter/generated_plugin_registrant.h"

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  // 托盘与任务栏能力：必须在引擎就绪后注册（需要 messenger），
  // 且要在 Show 之前——Dart 侧可能在首帧就调用 setCloseToTray。
  window_features_ = std::make_unique<WindowFeatures>();
  window_features_->Attach(GetHandle(), flutter_controller_->engine());

  // 桌面歌词独立窗口的桥：主引擎就绪后即可收到 Dart 的开关与歌词数据。
  desktop_lyric_bridge_ = std::make_unique<DesktopLyricBridge>();
  desktop_lyric_bridge_->Attach(GetHandle(), flutter_controller_->engine());

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  // 先关桌面歌词窗口：它持有第二个 Flutter 引擎，需在主窗口销毁前释放。
  if (desktop_lyric_bridge_) {
    desktop_lyric_bridge_->Detach();
    desktop_lyric_bridge_.reset();
  }
  if (window_features_) {
    window_features_->Detach();
    window_features_.reset();
  }
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // 托盘菜单与图标回调要先处理：它们的消息 ID 落在 WM_COMMAND 范围内，
  // 交给 Flutter 处理会被忽略或误判。
  if (window_features_ &&
      window_features_->HandleMessage(message, wparam, lparam)) {
    return 0;
  }

  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
    case WM_CLOSE:
      // 开启「关闭到托盘」时，关闭窗口只隐藏，不退出进程。
      // 返回 0 表示已处理，不要再往下走 DefWindowProc（那会真的销毁窗口）。
      if (window_features_ && window_features_->close_to_tray()) {
        ::ShowWindow(hwnd, SW_HIDE);
        return 0;
      }
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
