#include "window_features.h"

#include <flutter/encodable_value.h>
#include <flutter/engine_method_result.h>
#include <flutter/method_call.h>

#include <algorithm>

#include "resource.h"

namespace {

// 托盘图标的菜单项 ID。
constexpr UINT kMenuShow = 1001;
constexpr UINT kMenuQuit = 1002;

// 托盘提示文本的最大长度（含结尾 0）。
constexpr size_t kTrayTipMax = 128;

}  // namespace

WindowFeatures::WindowFeatures() {}

WindowFeatures::~WindowFeatures() {
  Detach();
}

void WindowFeatures::Attach(HWND hwnd, flutter::FlutterEngine* engine) {
  if (!hwnd || !engine) return;
  hwnd_ = hwnd;

  // 托盘用的小图标：直接复用应用图标资源，避免多一份图标文件。
  // 必须显式 LoadImage 到 SM_CXSMICON 尺寸，LoadIcon 拿到的是大图标，
  // 塞进托盘会被系统粗暴缩放，边缘发虚。
  icon_ = reinterpret_cast<HICON>(::LoadImage(
      ::GetModuleHandle(nullptr), MAKEINTRESOURCE(IDI_APP_ICON),
      IMAGE_ICON, ::GetSystemMetrics(SM_CXSMICON),
      ::GetSystemMetrics(SM_CYSMICON), LR_DEFAULTCOLOR));

  channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      engine->messenger(), "pomelo/window",
      &flutter::StandardMethodCodec::GetInstance());

  channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        const std::string& method = call.method_name();

        if (method == "setTaskbarProgress") {
          double value = -1.0;
          if (const auto* args =
                  std::get_if<flutter::EncodableMap>(call.arguments())) {
            auto it = args->find(flutter::EncodableValue("value"));
            if (it != args->end()) {
              if (const auto* d = std::get_if<double>(&it->second)) {
                value = *d;
              } else if (const auto* i =
                             std::get_if<int32_t>(&it->second)) {
                value = static_cast<double>(*i);
              }
            }
          }
          SetTaskbarProgress(value);
          result->Success();
          return;
        }

        if (method == "setCloseToTray") {
          bool enabled = false;
          if (const auto* args =
                  std::get_if<flutter::EncodableMap>(call.arguments())) {
            auto it = args->find(flutter::EncodableValue("enabled"));
            if (it != args->end()) {
              if (const auto* b = std::get_if<bool>(&it->second)) {
                enabled = *b;
              }
            }
          }
          SetCloseToTray(enabled);
          // 开启关闭到托盘时顺带把托盘图标显示出来——否则用户关窗后
          // 找不到任何入口把应用调回来。
          if (enabled) {
            SetTrayVisible(true);
          }
          result->Success();
          return;
        }

        if (method == "setTrayVisible") {
          bool visible = false;
          if (const auto* args =
                  std::get_if<flutter::EncodableMap>(call.arguments())) {
            auto it = args->find(flutter::EncodableValue("visible"));
            if (it != args->end()) {
              if (const auto* b = std::get_if<bool>(&it->second)) {
                visible = *b;
              }
            }
          }
          SetTrayVisible(visible);
          result->Success();
          return;
        }

        result->NotImplemented();
      });
}

void WindowFeatures::Detach() {
  if (channel_) {
    channel_->SetMethodCallHandler(nullptr);
    channel_.reset();
  }
  RemoveTrayIcon();
  if (icon_) {
    ::DestroyIcon(icon_);
    icon_ = nullptr;
  }
  hwnd_ = nullptr;
}

bool WindowFeatures::HandleMessage(UINT const message, WPARAM const wparam,
                                   LPARAM const lparam) {
  if (message == kTrayCallbackMessage) {
    // 托盘图标被点击。WM_LBUTTONUP 恢复窗口，右键弹菜单。
    switch (LOWORD(lparam)) {
      case WM_LBUTTONUP:
      case WM_LBUTTONDBLCLK:
        RestoreFromTray();
        return true;
      case WM_RBUTTONUP:
        ShowContextMenu();
        return true;
    }
    return true;
  }

  if (message == WM_COMMAND) {
    switch (LOWORD(wparam)) {
      case kMenuShow:
        RestoreFromTray();
        return true;
      case kMenuQuit:
        // 真退出：清掉托盘图标再关窗，否则托盘区会留一个死图标，
        // 直到用户把鼠标移上去系统才发现进程没了。
        RemoveTrayIcon();
        close_to_tray_ = false;
        hidden_to_tray_ = false;
        ::DestroyWindow(hwnd_);
        return true;
    }
  }

  return false;
}

void WindowFeatures::SetTaskbarProgress(double progress) {
  if (!hwnd_) return;

  // ITaskbarList3 是 COM 接口，每次用都新建：它很轻，且这样不必持有
  // 一个可能因资源管理器重启而失效的接口指针。
  ITaskbarList3* taskbar = nullptr;
  HRESULT hr = ::CoCreateInstance(CLSID_TaskbarList, nullptr,
                                  CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&taskbar));
  if (FAILED(hr) || !taskbar) return;

  if (SUCCEEDED(taskbar->HrInit())) {
    if (progress < 0.0) {
      taskbar->SetProgressState(hwnd_, TBPF_NOPROGRESS);
    } else {
      const double clamped = std::clamp(progress, 0.0, 1.0);
      // 0 与 1 之间用 NORMAL；用 INDETERMINATE 会让进度条一直来回滚，
      // 与「已完成的百分比」语义冲突。
      taskbar->SetProgressState(hwnd_, TBPF_NORMAL);
      taskbar->SetProgressValue(
          hwnd_, static_cast<ULONGLONG>(clamped * 1000), 1000ULL);
    }
  }
  taskbar->Release();
}

void WindowFeatures::SetTrayVisible(bool visible) {
  if (visible) {
    EnsureTrayIcon();
  } else {
    RemoveTrayIcon();
  }
}

void WindowFeatures::EnsureTrayIcon() {
  if (!hwnd_ || tray_visible_) return;

  NOTIFYICONDATAW nid = {};
  nid.cbSize = sizeof(nid);
  nid.hWnd = hwnd_;
  nid.uID = 1;
  nid.uFlags = NIF_ICON | NIF_MESSAGE | NIF_TIP;
  nid.uCallbackMessage = kTrayCallbackMessage;
  nid.hIcon = icon_;
  ::wcsncpy_s(nid.szTip, kTrayTipMax, L"柚子音乐",
              _TRUNCATE);

  if (::Shell_NotifyIconW(NIM_ADD, &nid)) {
    tray_visible_ = true;
  }
}

void WindowFeatures::RemoveTrayIcon() {
  if (!tray_visible_) return;
  NOTIFYICONDATAW nid = {};
  nid.cbSize = sizeof(nid);
  nid.hWnd = hwnd_;
  nid.uID = 1;
  ::Shell_NotifyIconW(NIM_DELETE, &nid);
  tray_visible_ = false;
}

void WindowFeatures::ShowContextMenu() {
  if (!hwnd_) return;

  HMENU menu = ::CreatePopupMenu();
  if (!menu) return;
  ::AppendMenuW(menu, MF_STRING, kMenuShow, L"显示主窗口");
  ::AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  ::AppendMenuW(menu, MF_STRING, kMenuQuit, L"退出");

  POINT pt;
  ::GetCursorPos(&pt);
  // 必须 SetForegroundWindow，否则点菜单外面菜单不会消失
  // （MSDN 对 TrackPopupMenu 的明确要求）。
  ::SetForegroundWindow(hwnd_);
  ::TrackPopupMenu(menu, TPM_RIGHTBUTTON, pt.x, pt.y, 0, hwnd_, nullptr);
  ::PostMessage(hwnd_, WM_NULL, 0, 0);
  ::DestroyMenu(menu);
}

void WindowFeatures::RestoreFromTray() {
  if (!hwnd_) return;
  hidden_to_tray_ = false;
  ::ShowWindow(hwnd_, SW_SHOW);
  ::ShowWindow(hwnd_, SW_RESTORE);
  ::SetForegroundWindow(hwnd_);
}
