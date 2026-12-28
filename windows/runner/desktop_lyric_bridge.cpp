#include "desktop_lyric_bridge.h"

#include <flutter/method_call.h>

namespace {

bool ReadBool(const flutter::EncodableMap* args, const char* key,
              bool* out) {
  if (!args || !out) return false;
  auto it = args->find(flutter::EncodableValue(std::string(key)));
  if (it == args->end()) return false;
  if (const auto* value = std::get_if<bool>(&it->second)) {
    *out = *value;
    return true;
  }
  return false;
}

bool ReadDouble(const flutter::EncodableMap* args, const char* key,
                double* out) {
  if (!args || !out) return false;
  auto it = args->find(flutter::EncodableValue(std::string(key)));
  if (it == args->end()) return false;
  if (const auto* value = std::get_if<double>(&it->second)) {
    *out = *value;
    return true;
  }
  if (const auto* value = std::get_if<int32_t>(&it->second)) {
    *out = static_cast<double>(*value);
    return true;
  }
  if (const auto* value = std::get_if<int64_t>(&it->second)) {
    *out = static_cast<double>(*value);
    return true;
  }
  return false;
}

bool ReadInt64(const flutter::EncodableValue* value, int64_t* out) {
  if (!value || !out) return false;
  if (const auto* v = std::get_if<int32_t>(value)) {
    *out = static_cast<int64_t>(*v);
    return true;
  }
  if (const auto* v = std::get_if<int64_t>(value)) {
    *out = *v;
    return true;
  }
  if (const auto* v = std::get_if<double>(value)) {
    *out = static_cast<int64_t>(*v);
    return true;
  }
  return false;
}

}  // namespace

DesktopLyricBridge::DesktopLyricBridge() {}

DesktopLyricBridge::~DesktopLyricBridge() { Detach(); }

void DesktopLyricBridge::Attach(HWND main_hwnd, flutter::FlutterEngine* engine) {
  if (!main_hwnd || !engine) return;
  channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          engine->messenger(), "pomelo/desktop_lyric",
          &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) { HandleCall(call, std::move(result)); });
}

void DesktopLyricBridge::Detach() {
  if (channel_) {
    channel_->SetMethodCallHandler(nullptr);
    channel_.reset();
  }
  if (window_) {
    window_->Close();
    window_.reset();
  }
}

void DesktopLyricBridge::EnsureWindow() {
  if (window_) return;
  window_ = std::make_unique<DesktopLyricWindow>(
      [this](double x, double y) { OnBoundsChanged(x, y); });
  window_->SetOptions(locked_, click_through_);
  if (has_lyric_) window_->SetLyric(lyric_payload_);
  if (has_position_) window_->SetPosition(position_ms_);
}

void DesktopLyricBridge::OnBoundsChanged(double x, double y) {
  if (!channel_) return;
  flutter::EncodableMap args;
  args[flutter::EncodableValue("x")] = flutter::EncodableValue(x);
  args[flutter::EncodableValue("y")] = flutter::EncodableValue(y);
  channel_->InvokeMethod(
      "onBoundsChanged", std::make_unique<flutter::EncodableValue>(args));
}

void DesktopLyricBridge::HandleCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  const std::string& method = call.method_name();
  const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());

  if (method == "show") {
    double x = 0;
    double y = 0;
    const bool has_position = ReadDouble(args, "x", &x) &&
                              ReadDouble(args, "y", &y);
    EnsureWindow();
    if (window_) window_->Show(has_position, x, y);
    result->Success();
    return;
  }

  if (method == "hide") {
    if (window_) window_->Hide();
    result->Success();
    return;
  }

  if (method == "setOptions") {
    bool locked = locked_;
    bool click_through = click_through_;
    ReadBool(args, "locked", &locked);
    ReadBool(args, "clickThrough", &click_through);
    locked_ = locked;
    click_through_ = click_through;
    if (window_) window_->SetOptions(locked_, click_through_);
    result->Success();
    return;
  }

  if (method == "setLyric") {
    if (const auto* payload = std::get_if<std::string>(call.arguments())) {
      lyric_payload_ = *payload;
      has_lyric_ = true;
      if (window_) window_->SetLyric(lyric_payload_);
    }
    result->Success();
    return;
  }

  if (method == "setPosition") {
    int64_t position_ms = 0;
    if (ReadInt64(call.arguments(), &position_ms)) {
      position_ms_ = position_ms;
      has_position_ = true;
      if (window_) window_->SetPosition(position_ms_);
    }
    result->Success();
    return;
  }

  result->NotImplemented();
}
