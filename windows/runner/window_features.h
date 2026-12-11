#ifndef RUNNER_WINDOW_FEATURES_H_
#define RUNNER_WINDOW_FEATURES_H_

#include <flutter/flutter_engine.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <windows.h>
#include <shellapi.h>
#include <shobjidl.h>

#include <memory>
#include <string>

// 托盘图标与任务栏进度条。
//
// 这两项都依赖 Win32 窗口句柄与消息循环，放在独立的类里而不是塞进
// FlutterWindow：FlutterWindow 是模板生成的，改动越少越容易跟上游对齐。
//
// 用法：FlutterWindow::OnCreate 里构造，MessageHandler 里转发 WM_COMMAND
// 与自定义托盘消息。
class WindowFeatures {
 public:
  WindowFeatures();
  ~WindowFeatures();

  // 绑定窗口句柄并注册 MethodChannel。窗口销毁前必须调用 Detach()。
  void Attach(HWND hwnd, flutter::FlutterEngine* engine);
  void Detach();

  // 处理窗口消息。返回 true 表示已消费，调用方不应再处理。
  bool HandleMessage(UINT const message, WPARAM const wparam,
                     LPARAM const lparam);

  // 任务栏进度：progress < 0 表示清除。
  void SetTaskbarProgress(double progress);

  // 关闭到托盘开关。
  void SetCloseToTray(bool enabled) { close_to_tray_ = enabled; }
  bool close_to_tray() const { return close_to_tray_; }

  // 托盘图标显隐。
  void SetTrayVisible(bool visible);

  // 窗口是否已被隐藏到托盘（用于区分「真退出」与「最小化到托盘」）。
  bool hidden_to_tray() const { return hidden_to_tray_; }

  // 自定义消息：托盘图标回调。
  static constexpr UINT kTrayCallbackMessage = WM_APP + 1;

 private:
  void EnsureTrayIcon();
  void RemoveTrayIcon();
  void ShowContextMenu();
  void RestoreFromTray();

  HWND hwnd_ = nullptr;
  HICON icon_ = nullptr;
  bool tray_visible_ = false;
  bool close_to_tray_ = false;
  bool hidden_to_tray_ = false;
  bool taskbar_button_created_ = false;

  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
};

#endif  // RUNNER_WINDOW_FEATURES_H_
