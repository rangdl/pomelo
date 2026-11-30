/// 插件声明的音源。
///
/// 宿主不内置任何平台映射：`key` 的语义完全由插件决定，宿主只做字符串比较。
class PluginSource {
  const PluginSource({
    required this.key,
    required this.name,
    this.qualities = const [],
    this.idSpace = 'private',
  });

  final String key;
  final String name;
  final List<String> qualities;

  /// `shared` 表示该 key 是公共命名空间；`private`（缺省）表示私域。
  final String idSpace;

  bool get isShared => idSpace == 'shared';

  static PluginSource? fromJson(dynamic raw) {
    if (raw is! Map) return null;
    final key = '${raw['key'] ?? ''}'.trim();
    if (key.isEmpty) return null;
    return PluginSource(
      key: key,
      name: '${raw['name'] ?? key}'.trim(),
      qualities: (raw['qualities'] as List?)?.map((e) => '$e').toList() ??
          const [],
      idSpace: raw['idSpace'] == 'shared' ? 'shared' : 'private',
    );
  }

  Map<String, dynamic> toJson() => {
        'key': key,
        'name': name,
        'qualities': qualities,
        'idSpace': idSpace,
      };
}
