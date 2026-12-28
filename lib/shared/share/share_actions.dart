import 'package:flutter/material.dart';
import 'package:share_plus/share_plus.dart';

import '../models/track.dart';
import '../widgets/top_toast.dart';
import 'share_text.dart';

/// 触发分享的控件在屏幕上的矩形，作为 iPad 分享面板的锚点。
///
/// 其它平台会忽略这个参数；拿不到布局盒时返回 null。
Rect? shareOriginOf(BuildContext context) {
  final box = context.findRenderObject();
  if (box is! RenderBox || !box.hasSize) return null;
  return box.localToGlobal(Offset.zero) & box.size;
}

/// 弹系统分享面板分享一段纯文本。
///
/// 分享是附加操作：失败只提示，不把异常抛回页面。
Future<void> sharePlainText(
  BuildContext context,
  String text, {
  String? subject,
  Rect? origin,
}) async {
  try {
    await SharePlus.instance.share(
      ShareParams(
        text: text,
        subject: subject,
        sharePositionOrigin: origin ?? shareOriginOf(context),
      ),
    );
  } catch (e) {
    if (context.mounted) TopToast.error('分享失败: $e');
  }
}

/// 分享一首曲目：标题 + 歌手，有分享链接则附上。
Future<void> shareTrack(
  BuildContext context,
  Track track, {
  String link = '',
  Rect? origin,
}) {
  return sharePlainText(
    context,
    buildTrackShareText(track, link: link),
    subject: track.title,
    origin: origin,
  );
}
