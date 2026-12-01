/// 评论时间的展示格式化（纯函数，不读取任何插件字段）。
///
/// 插件时间戳到 [DateTime] 的归一已经在兼容层完成，这里只负责显示文案：
/// 一个月内显示相对时间，更早显示日期。
String commentTimeText(DateTime? time, {DateTime? now}) {
  if (time == null) return '';
  final current = now ?? DateTime.now();
  final diff = current.difference(time);
  if (diff.isNegative || diff.inMinutes < 1) return '刚刚';
  if (diff.inHours < 1) return '${diff.inMinutes} 分钟前';
  if (diff.inDays < 1) return '${diff.inHours} 小时前';
  if (diff.inDays < 30) return '${diff.inDays} 天前';
  final local = time.toLocal();
  final mm = '${local.month}'.padLeft(2, '0');
  final dd = '${local.day}'.padLeft(2, '0');
  return '${local.year}-$mm-$dd';
}
