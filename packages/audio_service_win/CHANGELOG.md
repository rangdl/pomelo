## 0.1.0+1-pomelo

Pomelo 本地改动（相对上游 0.1.0）：

- `configure` 的 `appId` 在缺失时兜底为 `com.pomelo.pomelo`（与 runner 的
  `SetCurrentProcessExplicitAppUserModelID` 一致），避免 SMTC 的
  `AppMediaId` 落空。
- 新增 `AudioServiceWin.onError` 回调，宿主可把媒体控制失败接进运行日志。
- CMake 不再使用 `apply_standard_settings`：它注入的 `_HAS_EXCEPTIONS=0`
  会让本插件的 `try/catch`（捕获 `winrt::hresult_error`）编不过。

## 0.1.0

上游初始版本。
