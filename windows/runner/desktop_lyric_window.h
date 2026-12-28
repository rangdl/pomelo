#ifndef RUNNER_DESKTOP_LYRIC_WINDOW_H_
#define RUNNER_DESKTOP_LYRIC_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/encodable_value.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <windows.h>

#include <functional>
#include <memory>
#include <string>

#include "win32_window.h"

// Windows 桌面歌词独立窗口。
//
// 同一个 exe 内再起一个 Flutter 引擎（入口参数 --desktop-lyric），窗口本身
// 无边框、置顶、不进任务栏、不抢焦点；歌词内容由主引擎经 MethodChannel 转发，
// 复用主应用同一份 Dart 逐字扫光渲染（见 desktop_lyric_window.dart）。
//
// 窗口交互全部在原生侧完成：
// - 拖动：子 Flutter 视图收到左键按下时把消息转成 WM_NCLBUTTONDOWN/HTCAPTION，
//   由系统移动窗口，松手后经 WM_EXITSIZEMOVE 上报位置；
// - 锁定：拦截拖动（不改变鼠标命中的窗口层次）；
// - 鼠标穿透：给顶层窗口与 Flutter 子窗口都加 WS_EX_TRANSPARENT；
// - 置顶：Show 与选项变化时重新 SetWindowPos(HWND_TOPMOST)。
class DesktopLyricWindow : public Win32Window {
 public:
  using BoundsCallback = std::function<void(double x, double y)>;

  explicit DesktopLyricWindow(BoundsCallback on_bounds_changed);
  ~DesktopLyricWindow() override;

  // 懒创建窗口与第二个 Flutter 引擎；已创建时直接返回 true。
  bool EnsureWindow();

  // 显示（不抢焦点）。has_saved_position 为 true 时把窗口放到保存的位置
  // （超出显示器工作区会被钳回可见范围），否则放到主屏底部居中。
  void Show(bool has_saved_position, double saved_x, double saved_y);

  void Hide();

  // 锁定位置 / 鼠标穿透。
  void SetOptions(bool locked, bool click_through);

  // 下发整首歌词 JSON 与播放位置；引擎尚未就绪时先缓存，收到 ready 后补发。
  void SetLyric(const std::string& payload_json);
  void SetPosition(int64_t position_ms);

  // 立刻销毁窗口（应用退出时由桥接调用）。
  void Close();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  static LRESULT CALLBACK ViewWndProc(HWND window, UINT message,
                                      WPARAM wparam,
                                      LPARAM lparam) noexcept;

  void SubclassView();
  void UnsubclassView();
  void ResizeView();
  void ApplyWindowStyles();
  void PlaceWindow(bool has_saved_position, double saved_x, double saved_y);
  void FlushPendingToDart();
  void BeginDrag();
  void NotifyBounds();
  double WindowScale() const;

  BoundsCallback on_bounds_changed_;

  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      lyric_channel_;

  HWND view_hwnd_ = nullptr;
  WNDPROC original_view_proc_ = nullptr;

  bool visible_ = false;
  bool locked_ = false;
  bool click_through_ = false;
  bool lyric_ready_ = false;

  bool has_lyric_ = false;
  std::string lyric_payload_;
  bool has_position_ = false;
  int64_t position_ms_ = 0;
};

#endif  // RUNNER_DESKTOP_LYRIC_WINDOW_H_
