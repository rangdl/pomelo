import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../plugins/presentation/library_providers.dart';
import '../domain/local_library.dart';

/// 本地音乐库浏览视图。
enum LocalLibrarySection {
  tracks('曲目'),
  albums('专辑'),
  artists('歌手'),
  genres('流派');

  const LocalLibrarySection(this.label);

  /// 界面展示用的中文标签。
  final String label;
}

/// 本地音乐库浏览条件：搜索关键词 + 排序方式。
@immutable
class LocalLibraryQuery {
  const LocalLibraryQuery({this.search = '', this.sort = LocalTrackSort.title});

  /// 搜索关键词（按标题 / 歌手 / 专辑过滤），空串表示不过滤。
  final String search;

  /// 曲目排序方式。
  final LocalTrackSort sort;

  LocalLibraryQuery copyWith({String? search, LocalTrackSort? sort}) =>
      LocalLibraryQuery(search: search ?? this.search, sort: sort ?? this.sort);

  @override
  bool operator ==(Object other) =>
      other is LocalLibraryQuery &&
      other.search == search &&
      other.sort == sort;

  @override
  int get hashCode => Object.hash(search, sort);
}

class LocalLibraryQueryNotifier extends Notifier<LocalLibraryQuery> {
  @override
  LocalLibraryQuery build() => const LocalLibraryQuery();

  void setSearch(String value) {
    if (state.search == value) return;
    state = state.copyWith(search: value);
  }

  void setSort(LocalTrackSort value) {
    if (state.sort == value) return;
    state = state.copyWith(sort: value);
  }
}

final localLibraryQueryProvider =
    NotifierProvider<LocalLibraryQueryNotifier, LocalLibraryQuery>(
      LocalLibraryQueryNotifier.new,
    );

/// 本地库数据刷新版本号：扫描 / 归档写入新曲目后自增，驱动分页列表重载。
class LocalLibraryRevisionNotifier extends Notifier<int> {
  @override
  int build() => 0;

  void bump() => state = state + 1;
}

final localLibraryRevisionProvider =
    NotifierProvider<LocalLibraryRevisionNotifier, int>(
      LocalLibraryRevisionNotifier.new,
    );

/// 本地库专辑列表（随搜索关键词变化）。
final localAlbumsProvider = FutureProvider.autoDispose<List<LocalAlbum>>((
  ref,
) async {
  final search = ref.watch(localLibraryQueryProvider.select((q) => q.search));
  final repo = await ref.watch(trackLibraryRepositoryProvider.future);
  return repo.loadLocalAlbums(query: search);
});

/// 本地库歌手列表（随搜索关键词变化）。
final localArtistsProvider = FutureProvider.autoDispose<List<LocalArtist>>((
  ref,
) async {
  final search = ref.watch(localLibraryQueryProvider.select((q) => q.search));
  final repo = await ref.watch(trackLibraryRepositoryProvider.future);
  return repo.loadLocalArtists(query: search);
});

/// 本地库流派列表（随搜索关键词变化）。
final localGenresProvider = FutureProvider.autoDispose<List<LocalGenre>>((
  ref,
) async {
  final search = ref.watch(localLibraryQueryProvider.select((q) => q.search));
  final repo = await ref.watch(trackLibraryRepositoryProvider.future);
  return repo.loadLocalGenres(query: search);
});

/// 扫描 / 归档写入新曲目后刷新本地库视图：摘要重新查询，分页列表重置。
void refreshLocalLibrary(WidgetRef ref) {
  ref.invalidate(localAlbumsProvider);
  ref.invalidate(localArtistsProvider);
  ref.invalidate(localGenresProvider);
  ref.read(localLibraryRevisionProvider.notifier).bump();
}
