import 'dart:async';

import 'package:flutter/material.dart';

import '../media/media_contract.dart';

/// 可自动重试的网络图片。
///
/// Flutter 的 [Image] 只在 image 对象变化时重新 resolve：一次加载失败后，
/// 如果父组件不重建，它就永远停在 `errorBuilder` 的占位状态。封面走本地
/// 代理时，长时间后台后条目过期、负缓存冷却结束或网络恢复都需要给一次
/// 重试机会，否则用户只能退出页面重进才能看到封面。
///
/// 这里在加载失败后按退避间隔自动重试，并在 App 回到前台时立即再试一次；
/// 每次重试都会重新调用 [cachedArtworkUrl]（刷新代理登记）并清掉失败缓存。
/// 所有定时器与生命周期监听都在 [dispose] 中释放。
class RetryableNetworkImage extends StatefulWidget {
  const RetryableNetworkImage({
    super.key,
    required this.url,
    this.fit,
    this.cacheWidth,
    this.frameBuilder,
    this.providerFor,
    required this.errorBuilder,
  });

  /// 原始远端封面地址（http/https）。
  final String url;
  final BoxFit? fit;
  final int? cacheWidth;
  final ImageFrameBuilder? frameBuilder;

  /// 测试可注入的 provider 工厂；生产环境走 [NetworkImage] + [ResizeImage]。
  final ImageProvider<Object> Function(String url, int? cacheWidth)?
  providerFor;
  final ImageErrorWidgetBuilder errorBuilder;

  @override
  State<RetryableNetworkImage> createState() => _RetryableNetworkImageState();
}

class _RetryableNetworkImageState extends State<RetryableNetworkImage>
    with WidgetsBindingObserver {
  /// 自动重试的退避间隔；用完后不再定时重试，等 App 回前台或页面重建。
  static const List<Duration> _retryDelays = [
    Duration(seconds: 2),
    Duration(seconds: 5),
    Duration(seconds: 15),
    Duration(seconds: 30),
  ];

  int _attempt = 0;
  bool _failed = false;
  bool _failureScheduled = false;
  bool _observing = false;
  Timer? _retryTimer;

  @override
  void didUpdateWidget(covariant RetryableNetworkImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url ||
        oldWidget.cacheWidth != widget.cacheWidth) {
      _cancelRetry();
      _removeObserver();
      _failed = false;
      _failureScheduled = false;
      _attempt = 0;
    }
  }

  @override
  void dispose() {
    _cancelRetry();
    _removeObserver();
    super.dispose();
  }

  void _cancelRetry() {
    _retryTimer?.cancel();
    _retryTimer = null;
  }

  void _addObserver() {
    if (_observing) return;
    WidgetsBinding.instance.addObserver(this);
    _observing = true;
  }

  void _removeObserver() {
    if (!_observing) return;
    WidgetsBinding.instance.removeObserver(this);
    _observing = false;
  }

  void _onError() {
    // errorBuilder 在 build 阶段被调用，这里不能直接 setState / 建定时器。
    if (_failed || _failureScheduled) return;
    _failureScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _failureScheduled = false;
      if (!mounted) return;
      _markFailed();
    });
  }

  void _markFailed() {
    _failed = true;
    _addObserver();
    if (_attempt >= _retryDelays.length) return;
    _scheduleRetry();
  }

  void _scheduleRetry() {
    _cancelRetry();
    final delay = _retryDelays[_attempt.clamp(0, _retryDelays.length - 1)];
    _retryTimer = Timer(delay, _retryNow);
  }

  void _retryNow() {
    if (!mounted) return;
    _cancelRetry();
    _attempt++;
    _failed = false;
    // 重新解析地址（会刷新本地代理登记），换 key 强制新建 Image State
    // 重新 resolve；失败项已由 Flutter 自动从 ImageCache 驱逐。
    setState(() {});
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed || !_failed) return;
    // 长时间后台回来：重置退避计数，立即再试一次。
    _attempt = 0;
    _retryNow();
  }

  @override
  Widget build(BuildContext context) {
    final resolved = cachedArtworkUrl(widget.url);
    final provider =
        widget.providerFor?.call(resolved, widget.cacheWidth) ??
        ResizeImage.resizeIfNeeded(
          widget.cacheWidth,
          null,
          NetworkImage(resolved),
        );
    return Image(
      image: provider,
      // 失败后 Flutter 不会因为重建而重新 resolve（ResizeImage 相等），
      // 用 attempt 变化换 key 强制新建 Image State。
      key: ValueKey('$resolved#$_attempt'),
      fit: widget.fit,
      frameBuilder: widget.frameBuilder,
      errorBuilder: (context, error, stackTrace) {
        _onError();
        return widget.errorBuilder(context, error, stackTrace);
      },
    );
  }
}
