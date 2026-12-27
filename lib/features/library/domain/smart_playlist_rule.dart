import 'dart:convert';

/// 智能歌单规则：所有启用条件按 AND 组合，动态求值本地音乐库。
///
/// 字段对应「流派 / 歌手 / 收藏 / 播放次数 / 最近播放 / 时长」：
/// - [genre] / [artist]：空串表示不限；
/// - [loved]：null 不限，true 仅已收藏，false 仅未收藏；
/// - [minPlayCount]：播放次数下限；
/// - [playedWithinDays]：最近 N 天内播放过；
/// - [minDurationMs] / [maxDurationMs]：时长范围（毫秒）。
///
/// JSON 里只写启用的字段；缺失或空值表示不限。
class SmartPlaylistRule {
  const SmartPlaylistRule({
    this.genre = '',
    this.artist = '',
    this.loved,
    this.minPlayCount,
    this.playedWithinDays,
    this.minDurationMs,
    this.maxDurationMs,
  });

  final String genre;
  final String artist;
  final bool? loved;
  final int? minPlayCount;
  final int? playedWithinDays;
  final int? minDurationMs;
  final int? maxDurationMs;

  /// 是否没有任何生效条件（空规则不匹配任何曲目）。
  bool get isEmpty =>
      genre.trim().isEmpty &&
      artist.trim().isEmpty &&
      loved == null &&
      (minPlayCount == null || minPlayCount! <= 0) &&
      (playedWithinDays == null || playedWithinDays! <= 0) &&
      (minDurationMs == null || minDurationMs! <= 0) &&
      (maxDurationMs == null || maxDurationMs! <= 0);

  bool get hasCondition => !isEmpty;

  /// 时长下限（分钟），用于界面回显。
  int? get minDurationMinutes {
    final ms = minDurationMs;
    if (ms == null || ms <= 0) return null;
    return (ms / Duration.millisecondsPerMinute).round();
  }

  /// 时长上限（分钟），用于界面回显。
  int? get maxDurationMinutes {
    final ms = maxDurationMs;
    if (ms == null || ms <= 0) return null;
    return (ms / Duration.millisecondsPerMinute).round();
  }

  Map<String, Object?> toJson() {
    final out = <String, Object?>{};
    final g = genre.trim();
    if (g.isNotEmpty) out['genre'] = g;
    final a = artist.trim();
    if (a.isNotEmpty) out['artist'] = a;
    if (loved != null) out['loved'] = loved;
    if (minPlayCount != null && minPlayCount! > 0) {
      out['minPlayCount'] = minPlayCount;
    }
    if (playedWithinDays != null && playedWithinDays! > 0) {
      out['playedWithinDays'] = playedWithinDays;
    }
    if (minDurationMs != null && minDurationMs! > 0) {
      out['minDurationMs'] = minDurationMs;
    }
    if (maxDurationMs != null && maxDurationMs! > 0) {
      out['maxDurationMs'] = maxDurationMs;
    }
    return out;
  }

  String encode() => jsonEncode(toJson());

  static SmartPlaylistRule fromJson(Map<dynamic, dynamic> raw) {
    String text(String key) {
      final value = raw[key];
      return value is String ? value.trim() : '';
    }

    int? positive(String key) {
      final value = raw[key];
      final parsed = value is num
          ? value.toInt()
          : int.tryParse('${value ?? ''}');
      return parsed != null && parsed > 0 ? parsed : null;
    }

    final lovedValue = raw['loved'];
    return SmartPlaylistRule(
      genre: text('genre'),
      artist: text('artist'),
      loved: lovedValue is bool ? lovedValue : null,
      minPlayCount: positive('minPlayCount'),
      playedWithinDays: positive('playedWithinDays'),
      minDurationMs: positive('minDurationMs'),
      maxDurationMs: positive('maxDurationMs'),
    );
  }

  /// 解析 `playlists.rules_json`；为空或结构损坏时返回 null。
  static SmartPlaylistRule? decode(String? raw) {
    final text = raw?.trim() ?? '';
    if (text.isEmpty) return null;
    try {
      final decoded = jsonDecode(text);
      if (decoded is! Map) return null;
      return fromJson(decoded);
    } catch (_) {
      return null;
    }
  }

  /// 规则摘要（歌单详情/列表展示用）；空规则返回「未设置条件」。
  String get summary {
    final parts = <String>[];
    if (genre.trim().isNotEmpty) parts.add('流派：${genre.trim()}');
    if (artist.trim().isNotEmpty) parts.add('歌手：${artist.trim()}');
    if (loved == true) parts.add('已收藏');
    if (loved == false) parts.add('未收藏');
    if (minPlayCount != null && minPlayCount! > 0) {
      parts.add('播放≥${minPlayCount!}次');
    }
    if (playedWithinDays != null && playedWithinDays! > 0) {
      parts.add('近${playedWithinDays!}天播放过');
    }
    final min = minDurationMinutes;
    final max = maxDurationMinutes;
    if (min != null && max != null) {
      parts.add('时长 $min–$max 分钟');
    } else if (min != null) {
      parts.add('时长≥$min 分钟');
    } else if (max != null) {
      parts.add('时长≤$max 分钟');
    }
    return parts.isEmpty ? '未设置条件' : parts.join(' · ');
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SmartPlaylistRule &&
          other.genre == genre &&
          other.artist == artist &&
          other.loved == loved &&
          other.minPlayCount == minPlayCount &&
          other.playedWithinDays == playedWithinDays &&
          other.minDurationMs == minDurationMs &&
          other.maxDurationMs == maxDurationMs;

  @override
  int get hashCode => Object.hash(
    genre,
    artist,
    loved,
    minPlayCount,
    playedWithinDays,
    minDurationMs,
    maxDurationMs,
  );
}
