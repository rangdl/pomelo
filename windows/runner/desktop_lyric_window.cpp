#include "desktop_lyric_window.h"

#include <dwmapi.h>
#include <flutter/engine_method_result.h>
#include <flutter/method_call.h>
#include <flutter_windows.h>

#include <algorithm>
#include <cmath>

namespace {

// 窗口逻辑尺寸：与 Dart 的 AppDesktopLyricWindow 令牌保持一致。
// 按所在显示器 DPI 换算成物理像素。
constexpr double kWindowWidthDip = 960;
constexpr double kWindowHeightDip = 150;

// 默认位置距主屏工作区底边的距离（逻辑像素）。
constexpr double kBottomMarginDip = 96;

// 子 Flutter 视图窗口上挂载父窗口指针的属性名。
constexpr wchar_t kLyricPropName[] = L"PomeloDesktopLyricWindow";

int DipToPixels(double dip, double scale) {
  return static_cast<int>(std::lround(dip * scale));
}

}  // namespace

DesktopLyricWindow::DesktopLyricWindow(BoundsCallback on_bounds_changed)
    : on_bounds_changed_(std::move(on_bounds_changed)) {}

DesktopLyricWindow::~DesktopLyricWindow() { Close(); }

double DesktopLyricWindow::WindowScale() const {
  HWND hwnd = GetHandle();
  if (!hwnd) return 1.0;
  // 与 win32_window.cpp 保持一致：按窗口所在显示器的 DPI 换算。
  HMONITOR monitor = ::MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
  const UINT dpi = FlutterDesktopGetDpiForMonitor(monitor);
  return dpi > 0 ? dpi / 96.0 : 1.0;
}

bool DesktopLyricWindow::EnsureWindow() {
  if (GetHandle()) return true;
  const bool created =
      Create(L"Pomelo Desktop Lyric", Point(0, 0),
             Size(static_cast<unsigned int>(kWindowWidthDip),
                  static_cast<unsigned int>(kWindowHeightDip))) &&
      GetHandle() != nullptr;
  if (!created) Close();
  return created;
}

bool DesktopLyricWindow::OnCreate() {
  HWND hwnd = GetHandle();
  if (!hwnd) return false;

  ApplyWindowStyles();

  // 应用图标作为窗口图标（无边框窗口看不到，但便于系统识别与任务栏设置）。
  const int width = DipToPixels(kWindowWidthDip, WindowScale());
  const int height = DipToPixels(kWindowHeightDip, WindowScale());
  ::SetWindowPos(hwnd, HWND_TOPMOST, 0, 0, width, height,
                 SWP_NOMOVE | SWP_NOACTIVATE | SWP_FRAMECHANGED);

  // 第二个 Flutter 引擎：默认入口 main(+List<String>)，靠参数切到歌词窗口分支。
  flutter::DartProject project(L"data");
  project.set_dart_entrypoint_arguments({"--desktop-lyric"});
  flutter_controller_ =
      std::make_unique<flutter::FlutterViewController>(width, height, project);
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    flutter_controller_.reset();
    return false;
  }
  // 第二个引擎不注册插件：桌面歌词分支只用 Flutter 基础渲染与自建通道，
  // 避免 window_manager 等全局插件在第二个引擎里重复接管窗口。
  view_hwnd_ = flutter_controller_->view()->GetNativeWindow();
  if (!view_hwnd_) {
    flutter_controller_.reset();
    return false;
  }
  ::SetParent(view_hwnd_, hwnd);
  ResizeView();
  SubclassView();

  lyric_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "pomelo/desktop_lyric_view",
          &flutter::StandardMethodCodec::GetInstance());
  lyric_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() == "ready") {
          lyric_ready_ = true;
          result->Success();
          FlushPendingToDart();
          return;
        }
        result->NotImplemented();
      });
  return true;
}

void DesktopLyricWindow::OnDestroy() {
  UnsubclassView();
  if (lyric_channel_) {
    lyric_channel_->SetMethodCallHandler(nullptr);
    lyric_channel_.reset();
  }
  lyric_ready_ = false;
  flutter_controller_.reset();
  view_hwnd_ = nullptr;
  visible_ = false;
}

void DesktopLyricWindow::ApplyWindowStyles() {
  HWND hwnd = GetHandle();
  if (!hwnd) return;

  // 无边框弹层：去掉标题栏与可调边框，不进任务栏也不参与 Alt+Tab。
  ::SetWindowLongPtrW(hwnd, GWL_STYLE, WS_POPUP);
  LONG_PTR ex_style =
      WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_TOPMOST;
  if (click_through_) ex_style |= WS_EX_LAYERED | WS_EX_TRANSPARENT;
  ::SetWindowLongPtrW(hwnd, GWL_EXSTYLE, ex_style);
  if (click_through_) {
    // Windows 下鼠标穿透的标准组合：WS_EX_LAYERED + WS_EX_TRANSPARENT。
    // 必须配全不透明 alpha，否则分层窗口不会绘制内容。
    ::SetLayeredWindowAttributes(hwnd, 0, 255, LWA_ALPHA);
  }

  // Windows 11 圆角（DWMWA_WINDOW_CORNER_PREFERENCE = 33，DWMWCP_ROUND = 2）。
  // 旧系统不支持该属性，调用失败无需处理。
  const int corner_preference = 2;
  ::DwmSetWindowAttribute(hwnd, 33, &corner_preference,
                          sizeof(corner_preference));
}

void DesktopLyricWindow::ResizeView() {
  HWND hwnd = GetHandle();
  if (!hwnd || !view_hwnd_) return;
  RECT rect;
  if (!::GetClientRect(hwnd, &rect)) return;
  ::MoveWindow(view_hwnd_, rect.left, rect.top, rect.right - rect.left,
               rect.bottom - rect.top, TRUE);
}

void DesktopLyricWindow::SubclassView() {
  if (!view_hwnd_ || original_view_proc_) return;
  ::SetPropW(view_hwnd_, kLyricPropName, this);
  original_view_proc_ = reinterpret_cast<WNDPROC>(::SetWindowLongPtrW(
      view_hwnd_, GWLP_WNDPROC,
      reinterpret_cast<LONG_PTR>(&DesktopLyricWindow::ViewWndProc)));
  if (!original_view_proc_) ::RemovePropW(view_hwnd_, kLyricPropName);
}

void DesktopLyricWindow::UnsubclassView() {
  if (!view_hwnd_ || !original_view_proc_) return;
  ::SetWindowLongPtrW(view_hwnd_, GWLP_WNDPROC,
                      reinterpret_cast<LONG_PTR>(original_view_proc_));
  ::RemovePropW(view_hwnd_, kLyricPropName);
  original_view_proc_ = nullptr;
}

LRESULT CALLBACK DesktopLyricWindow::ViewWndProc(HWND window, UINT message,
                                                 WPARAM wparam,
                                                 LPARAM lparam) noexcept {
  auto* self = reinterpret_cast<DesktopLyricWindow*>(
      ::GetPropW(window, kLyricPropName));
  if (!self || !self->original_view_proc_) {
    return ::DefWindowProcW(window, message, wparam, lparam);
  }
  if (message == WM_MOUSEACTIVATE) return MA_NOACTIVATE;
  if ((message == WM_LBUTTONDOWN || message == WM_LBUTTONDBLCLK) &&
      !self->locked_ && !self->click_through_) {
    self->BeginDrag();
    return 0;
  }
  return ::CallWindowProcW(self->original_view_proc_, window, message, wparam,
                           lparam);
}

void DesktopLyricWindow::BeginDrag() {
  HWND hwnd = GetHandle();
  if (!hwnd || locked_ || click_through_) return;
  // 交给系统进入窗口移动循环；松手后主窗口收到 WM_EXITSIZEMOVE 再上报位置。
  ::ReleaseCapture();
  ::SendMessageW(hwnd, WM_NCLBUTTONDOWN, static_cast<WPARAM>(HTCAPTION), 0);
}

void DesktopLyricWindow::PlaceWindow(bool has_saved_position, double saved_x,
                                     double saved_y) {
  HWND hwnd = GetHandle();
  if (!hwnd) return;

  const double scale = WindowScale();
  const int width = DipToPixels(kWindowWidthDip, scale);
  const int height = DipToPixels(kWindowHeightDip, scale);
  int x = 0;
  int y = 0;

  if (has_saved_position) {
    x = static_cast<int>(std::lround(saved_x));
    y = static_cast<int>(std::lround(saved_y));
    // 上次可能停在已拔掉的副屏：钳回最近显示器的工作区。
    RECT rect{x, y, x + width, y + height};
    HMONITOR monitor = ::MonitorFromRect(&rect, MONITOR_DEFAULTTONEAREST);
    MONITORINFO info = {sizeof(MONITORINFO)};
    if (monitor && ::GetMonitorInfoW(monitor, &info)) {
      if (x + width > info.rcWork.right) x = info.rcWork.right - width;
      if (x < info.rcWork.left) x = info.rcWork.left;
      if (y + height > info.rcWork.bottom) y = info.rcWork.bottom - height;
      if (y < info.rcWork.top) y = info.rcWork.top;
    }
  } else {
    POINT origin{0, 0};
    HMONITOR monitor =
        ::MonitorFromPoint(origin, MONITOR_DEFAULTTOPRIMARY);
    RECT work{0, 0, 1920, 1080};
    MONITORINFO info = {sizeof(MONITORINFO)};
    if (monitor && ::GetMonitorInfoW(monitor, &info)) work = info.rcWork;
    const int work_width = work.right - work.left;
    const int margin = DipToPixels(kBottomMarginDip, scale);
    x = work.left + (work_width - width) / 2;
    y = work.bottom - height - margin;
  }

  ::SetWindowPos(hwnd, HWND_TOPMOST, x, y, width, height,
                 SWP_NOACTIVATE | SWP_FRAMECHANGED);
}

void DesktopLyricWindow::Show(bool has_saved_position, double saved_x,
                              double saved_y) {
  if (!EnsureWindow()) return;
  HWND hwnd = GetHandle();
  if (!hwnd) return;
  PlaceWindow(has_saved_position, saved_x, saved_y);
  ::ShowWindow(hwnd, SW_SHOWNOACTIVATE);
  ::SetWindowPos(hwnd, HWND_TOPMOST, 0, 0, 0, 0,
                 SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW);
  visible_ = true;
  if (flutter_controller_) flutter_controller_->ForceRedraw();
}

void DesktopLyricWindow::Hide() {
  HWND hwnd = GetHandle();
  if (!hwnd) return;
  ::ShowWindow(hwnd, SW_HIDE);
  visible_ = false;
}

void DesktopLyricWindow::SetOptions(bool locked, bool click_through) {
  locked_ = locked;
  click_through_ = click_through;
  HWND hwnd = GetHandle();
  if (!hwnd) return;

  LONG_PTR ex_style = ::GetWindowLongPtrW(hwnd, GWL_EXSTYLE);
  ex_style |= WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE;
  if (click_through_) {
    // WS_EX_TRANSPARENT 需配 WS_EX_LAYERED 才能在跨进程命中测试中被跳过。
    ex_style |= WS_EX_LAYERED | WS_EX_TRANSPARENT;
  } else {
    ex_style &= ~(WS_EX_LAYERED | WS_EX_TRANSPARENT);
  }
  ::SetWindowLongPtrW(hwnd, GWL_EXSTYLE, ex_style);
  if (click_through_) {
    ::SetLayeredWindowAttributes(hwnd, 0, 255, LWA_ALPHA);
  }

  // 穿透必须同时作用于 Flutter 子窗口，否则子窗口仍会吃掉鼠标。
  if (view_hwnd_) {
    LONG_PTR view_style = ::GetWindowLongPtrW(view_hwnd_, GWL_EXSTYLE);
    if (click_through_) {
      view_style |= WS_EX_TRANSPARENT;
    } else {
      view_style &= ~WS_EX_TRANSPARENT;
    }
    ::SetWindowLongPtrW(view_hwnd_, GWL_EXSTYLE, view_style);
  }
  ::SetWindowPos(hwnd, HWND_TOPMOST, 0, 0, 0, 0,
                 SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE |
                     SWP_FRAMECHANGED);
}

void DesktopLyricWindow::SetLyric(const std::string& payload_json) {
  lyric_payload_ = payload_json;
  has_lyric_ = true;
  if (!lyric_ready_ || !lyric_channel_) return;
  lyric_channel_->InvokeMethod(
      "setLyric", std::make_unique<flutter::EncodableValue>(lyric_payload_));
}

void DesktopLyricWindow::SetPosition(int64_t position_ms) {
  position_ms_ = position_ms;
  has_position_ = true;
  if (!lyric_ready_ || !lyric_channel_) return;
  lyric_channel_->InvokeMethod(
      "setPosition",
      std::make_unique<flutter::EncodableValue>(position_ms_));
}

void DesktopLyricWindow::FlushPendingToDart() {
  if (!lyric_ready_ || !lyric_channel_) return;
  if (has_lyric_) {
    lyric_channel_->InvokeMethod(
        "setLyric", std::make_unique<flutter::EncodableValue>(lyric_payload_));
  }
  if (has_position_) {
    lyric_channel_->InvokeMethod(
        "setPosition",
        std::make_unique<flutter::EncodableValue>(position_ms_));
  }
}

void DesktopLyricWindow::NotifyBounds() {
  HWND hwnd = GetHandle();
  if (!hwnd || !on_bounds_changed_) return;
  RECT rect;
  if (!::GetWindowRect(hwnd, &rect)) return;
  on_bounds_changed_(static_cast<double>(rect.left),
                     static_cast<double>(rect.top));
}

void DesktopLyricWindow::Close() {
  HWND hwnd = GetHandle();
  if (hwnd) ::DestroyWindow(hwnd);
}

LRESULT DesktopLyricWindow::MessageHandler(HWND window, UINT const message,
                                           WPARAM const wparam,
                                           LPARAM const lparam) noexcept {
  switch (message) {
    case WM_SIZE:
      ResizeView();
      return 0;

    case WM_DPICHANGED: {
      // 换到不同 DPI 的显示器后，按新的缩放重设逻辑尺寸并保留建议位置。
      const RECT* suggested = reinterpret_cast<const RECT*>(lparam);
      const double scale = WindowScale();
      const int width = DipToPixels(kWindowWidthDip, scale);
      const int height = DipToPixels(kWindowHeightDip, scale);
      const int x = suggested ? suggested->left : 0;
      const int y = suggested ? suggested->top : 0;
      ::SetWindowPos(window, nullptr, x, y, width, height,
                     SWP_NOZORDER | SWP_NOACTIVATE);
      return 0;
    }

    case WM_MOUSEACTIVATE:
      return MA_NOACTIVATE;

    case WM_NCHITTEST:
      if (click_through_) return HTTRANSPARENT;
      if (locked_) return HTCLIENT;
      return HTCAPTION;

    case WM_EXITSIZEMOVE:
      NotifyBounds();
      return 0;

    case WM_CLOSE:
      // 桌面歌词窗口只能由设置开关关闭，不响应系统关闭请求。
      return 0;

    default:
      break;
  }
  return Win32Window::MessageHandler(window, message, wparam, lparam);
}
