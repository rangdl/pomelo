/// 版本号逐段数字比较。
///
/// 按 `.` / `-` / `+` / `_` 切段，只比较数字；非数字段按 0 处理，缺失段按 0。
/// 返回负数表示 [a] 更旧，0 表示相等，正数表示 [a] 更新。
///
/// 例：`1.10.0` > `1.9.9`，`2.0` == `2.0.0`。
int compareVersions(String a, String b) {
  final left = a.trim().split(RegExp(r'[.\-+_]'));
  final right = b.trim().split(RegExp(r'[.\-+_]'));
  final length = left.length > right.length ? left.length : right.length;
  for (var i = 0; i < length; i++) {
    final x = i < left.length ? (int.tryParse(left[i]) ?? 0) : 0;
    final y = i < right.length ? (int.tryParse(right[i]) ?? 0) : 0;
    if (x != y) return x - y;
  }
  return 0;
}

/// [candidate] 是否严格比 [installed] 新。
///
/// 更新提示只认这个：相等或更低都不该提示，否则用户会被引导降级。
bool isNewerVersion(String candidate, String installed) =>
    compareVersions(candidate, installed) > 0;
