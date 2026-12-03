import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// 一页数据的加载器：返回本页条目与是否到底。
typedef PageLoader<T> = Future<({List<T> data, bool isEnd})> Function(int page);

/// 分页列表的成功态。
///
/// 首屏（还没有任何一页成功）的加载/失败由外层的 `AsyncValue` 表达；
/// 这里只描述「已经有一页以上数据」之后的追加进度，因此翻页失败不会把
/// 已加载的条目退回整页错误。
@immutable
class PagedState<T> {
  const PagedState({
    this.items = const [],
    this.page = 0,
    this.end = false,
    this.loadingMore = false,
    this.error,
  });

  /// 已加载的全部条目。
  final List<T> items;

  /// 已成功加载的页数（0 表示还没有任何一页成功过）。
  final int page;

  /// 是否已经到底。
  final bool end;

  /// 是否正在追加下一页（首屏加载不走这里，见 [PagedController.state]）。
  final bool loadingMore;

  /// 追加下一页失败的原因；成功后清空。
  final Object? error;

  /// 是否还有下一页。
  bool get hasMore => !end;

  PagedState<T> copyWith({
    List<T>? items,
    int? page,
    bool? end,
    bool? loadingMore,
    Object? error,
    bool clearError = false,
  }) {
    return PagedState<T>(
      items: items ?? this.items,
      page: page ?? this.page,
      end: end ?? this.end,
      loadingMore: loadingMore ?? this.loadingMore,
      error: clearError ? null : (error ?? this.error),
    );
  }
}

/// 分页列表控制器：用 Riverpod 的 [AsyncValue] 承载状态。
///
/// 状态分两层：
/// - **首屏**：[AsyncLoading] → [AsyncData] / [AsyncError]；
/// - **追加**：成功值里的 [PagedState.loadingMore] / [PagedState.error]，
///   已有条目始终保留。
///
/// 用法：页面持有实例，在 `initState` 调 [start]，在 `dispose` 调 [dispose]；
/// 换数据源（切标签、切插件）时更新闭包读取的字段后再调 [start]。
///
/// 这是一个 [ValueNotifier]，配合 `PagedView` 或 `AnimatedBuilder` 使用；
/// 状态本身可以脱离 widget 树单独测试。
class PagedController<T> extends ValueNotifier<AsyncValue<PagedState<T>>> {
  PagedController(this._loader) : super(const AsyncLoading());

  final PageLoader<T> _loader;
  int _generation = 0;
  Future<void>? _inFlight;
  bool _disposed = false;

  /// 当前状态。
  AsyncValue<PagedState<T>> get state => value;

  /// 重置为「还没有任何数据」。
  void reset() {
    _generation += 1;
    // 旧请求已被作废，释放槽位，否则下一次 load() 会直接拿到旧 Future。
    _inFlight = null;
    _emit(AsyncData(PagedState<T>()));
  }

  /// 从第一页重新开始，并丢弃未完成的旧请求。
  Future<void> start() {
    _generation += 1;
    _inFlight = null;
    _emit(const AsyncLoading());
    return load();
  }

  /// 加载下一页；首屏失败后调用即重试第一页。
  ///
  /// 同一时刻只允许一个请求，重复调用返回同一个 Future。
  Future<void> load() {
    final inFlight = _inFlight;
    if (inFlight != null) return inFlight;
    final future = _doLoad();
    _inFlight = future;
    future.whenComplete(() {
      if (identical(_inFlight, future)) _inFlight = null;
    });
    return future;
  }

  Future<void> _doLoad() async {
    if (_disposed) return;
    final generation = _generation;
    var current = value.value;
    if (current == null) {
      // 首屏失败后的重试：回到 loading，再重新请求第一页。
      _emit(const AsyncLoading());
      current = const PagedState();
    }
    if (current.end || current.loadingMore) return;

    final nextPage = current.page + 1;
    _emit(AsyncData(current.copyWith(loadingMore: true, clearError: true)));
    try {
      final result = await _loader(nextPage);
      if (_disposed || generation != _generation) return;
      final base = value.value ?? current;
      _emit(
        AsyncData(
          PagedState<T>(
            items: [...base.items, ...result.data],
            page: nextPage,
            // 插件返回空页也视为到底，避免无意义地继续请求。
            end: result.isEnd || result.data.isEmpty,
          ),
        ),
      );
    } catch (error, stackTrace) {
      if (_disposed || generation != _generation) return;
      final base = value.value ?? current;
      if (base.page == 0) {
        _emit(AsyncError(error, stackTrace));
      } else {
        _emit(AsyncData(base.copyWith(loadingMore: false, error: error)));
      }
    }
  }

  void _emit(AsyncValue<PagedState<T>> next) {
    if (_disposed) return;
    value = next;
  }

  @override
  void dispose() {
    _disposed = true;
    _generation += 1;
    super.dispose();
  }
}
