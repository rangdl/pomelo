part of '../audio_player_service.dart';

/// 包一层：每次订阅先发射 [current]，再转发源流事件。
///
/// [source] 必须是广播流（[positionStream] 的来源已是广播），否则多订阅者
/// 会互斥——mpv 原始流只能被 [_wireStreams] 订阅一次。
Stream<T> _withCurrent<T>(Stream<T> source, T Function() current) {
  return Stream<T>.multi((controller) {
    controller.add(current());
    final sub = source.listen(
      controller.add,
      onError: controller.addError,
      onDone: controller.close,
    );
    controller.onCancel = sub.cancel;
  });
}
