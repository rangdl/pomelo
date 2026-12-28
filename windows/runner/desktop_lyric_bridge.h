#ifndef RUNNER_DESKTOP_LYRIC_BRIDGE_H_
#define RUNNER_DESKTOP_LYRIC_BRIDGE_H_

#include <flutter/encodable_value.h>
#include <flutter/flutter_engine.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <windows.h>

#include <memory>
#include <string>

#include "desktop_lyric_window.h"

// 主引擎与桌面歌词窗口之间的桥。
//
// 主引擎 Dart 经 `pomelo/desktop_lyric` 下发 show/hide/setOptions/setLyric/
// setPosition；原生按需创建 DesktopLyricWindow 并缓存最新状态，等歌词窗口
// 的第二个 Flutter 引擎就绪（`pomelo/desktop_lyric_view` 的 ready）后补发。
// 用户拖动窗口结束时经同一主通道回调 onBoundsChanged。
class DesktopLyricBridge {
 public:
  DesktopLyricBridge();
  ~DesktopLyricBridge();

  // 绑定主引擎与主窗口；窗口销毁前必须 Detach()。
  void Attach(HWND main_hwnd, flutter::FlutterEngine* engine);
  void Detach();

 private:
  void HandleCall(const flutter::MethodCall<flutter::EncodableValue>& call,
                  std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                      result);
  void EnsureWindow();
  void OnBoundsChanged(double x, double y);

  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
  std::unique_ptr<DesktopLyricWindow> window_;

  bool locked_ = false;
  bool click_through_ = false;
  bool has_lyric_ = false;
  std::string lyric_payload_;
  bool has_position_ = false;
  int64_t position_ms_ = 0;
};

#endif  // RUNNER_DESKTOP_LYRIC_BRIDGE_H_
