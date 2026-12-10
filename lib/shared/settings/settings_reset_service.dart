// 已被 lib/features/settings/application/settings_reset_service.dart 取代。
//
// 移动原因：编排层要读 settings 与 plugins 的 Notifier，属于 application；
// 而 shared/ 不得 import features/（架构硬规则 8）。白名单常量仍留在
// lib/shared/settings/reset_defaults.dart（纯常量，无依赖）。
