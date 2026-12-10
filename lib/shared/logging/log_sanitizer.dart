/// 日志脱敏：把可能带签名 / 凭据 / 个人标识的文本换成可读的占位。
///
/// 为什么必须做：日志会通过「设置 → 运行日志 → 导出」被 `share_plus`
/// 发出去（发给开发者排查、贴到 issue）。而取链阶段记录的播放地址里带着
/// CDN 的签名与时效参数——泄露出去等于把用户的可用链接送人，也可能连带
/// 暴露账号（部分平台把 uid / token 放在 query 里）。
///
/// 设计取舍：
/// - **保留 scheme + host + path 的形态信息**：排查时最需要知道「打到哪个
///   域名、哪条路径」，而不是完整签名串。query 与 fragment 一律抹掉。
/// - **按字段名脱敏**：`token` / `cookie` / `password` 这类键的值直接替换，
///   即使它长得不像 URL。
/// - **纯函数**：不依赖 Flutter，便于单测；[AppLogger] 在写盘与导出两处调用。
library;

/// 脱敏后的占位标记。统一用方括号形式，便于日志页搜索。
const String redactedMark = '[REDACTED]';
const String redactedUrlMark = '[URI_REDACTED]';

/// 需要整值替换的键名（小写比较，命中即替换）。
///
/// 用「包含」而非「相等」匹配：`access_token` / `refreshToken` /
/// `x-auth-token` 都要命中。
const List<String> _sensitiveKeys = [
  'token',
  'authorization',
  'auth',
  'cookie',
  'password',
  'passwd',
  'secret',
  'apikey',
  'api_key',
  'signature',
  'sign',
  'user_id',
  'userid',
  'uid',
  'session',
  'credential',
  'private_key',
];

/// 形如 `key=value` / `key: value` / `"key":"value"` 的键值对。
///
/// 只匹配「键名在敏感表里」的，避免把普通字段也抹掉。
final RegExp _keyValue = RegExp(
  r'''(["']?)([A-Za-z0-9_\-]+)\1(\s*[:=]\s*)(?:"([^"]*)"|'([^']*)'|([^\s,;&}\)]+))''',
);

/// 一条完整 URL（含 query / fragment），用于整段替换。
///
/// 刻意不要求 scheme：取链日志里也常出现 `//host/path?sign=...` 或裸
/// `host/path?...`。后者太容易误伤普通文本，这里只处理带 scheme 与
/// 协议相对地址。
final RegExp _url = RegExp(
  r'''(?:[a-zA-Z][a-zA-Z0-9+.\-]*://|//)[^\s"'<>\\]+''',
);

/// 对一段文本做脱敏。
///
/// 顺序很重要：**先处理 URL，再处理键值对**。反过来的话，URL 里的
/// `token=xxx` 会先被键值规则替换，留下半截 URL，反而更难读。
String sanitizeLogText(String input) {
  if (input.isEmpty) return input;
  var text = input.replaceAllMapped(_url, (m) => _redactUrl(m.group(0)!));
  text = text.replaceAllMapped(_keyValue, _redactPair);
  return text;
}

/// URL 只保留 `scheme://host/path`，query 与 fragment 整体替换。
///
/// 解析失败时退化成「抹掉问号之后的一切」——宁可多抹，不可漏。
String _redactUrl(String raw) {
  final uri = Uri.tryParse(raw);
  if (uri == null) {
    final cut = raw.indexOf('?');
    return cut < 0 ? raw : '${raw.substring(0, cut)}$redactedUrlMark';
  }
  if (!uri.hasQuery && !uri.hasFragment) return raw;
  final origin = uri.hasAuthority
      ? '${uri.scheme.isEmpty ? '' : '${uri.scheme}:'}//${uri.authority}${uri.path}'
      : '${uri.scheme}:${uri.path}';
  return '$origin$redactedUrlMark';
}

/// 敏感键的值替换成 [redactedMark]，保留键名与分隔符（便于判断「有这个字段」）。
String _redactPair(Match m) {
  final key = (m.group(2) ?? '').toLowerCase();
  if (!_isSensitive(key)) return m.group(0)!;
  final quote = m.group(1) ?? '';
  final sep = m.group(3) ?? '';
  // JSON 形态（带引号）用双引号包住占位，保持可解析。
  final value = quote.isEmpty ? redactedMark : '$quote$redactedMark$quote';
  return '$quote${m.group(2)}$quote$sep$value';
}

bool _isSensitive(String key) {
  if (key.isEmpty) return false;
  for (final needle in _sensitiveKeys) {
    if (key.contains(needle)) return true;
  }
  return false;
}

/// 对一整条日志（消息 + 字段值 + 详情 + 堆栈）脱敏。
///
/// 单独提供是为了让 [AppLogger] 只在**写盘 / 导出**时调用一次，
/// 而不是每处调用点各写一遍。
String sanitizeLogLine(String line) => sanitizeLogText(line);
