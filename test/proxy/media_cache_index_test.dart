import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/playback/data/media_cache_index.dart';

/// 缓存索引的真 LRU：读盘命中会更新最近访问时间，淘汰时先删最久未访问的。
void main() {
  late Directory tmp;
  late File file;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('pomelo_cache_index');
    file = File('${tmp.path}/cache_index.json');
  });

  tearDown(() async {
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  test('LRU 顺序：访问过的条目不先被淘汰', () {
    final index = MediaCacheIndex(file);
    final t0 = DateTime(2026, 1, 1, 10, 0, 0);
    index.touch('a', sizeBytes: 100, kind: 'audio', now: t0);
    index.touch(
      'b',
      sizeBytes: 100,
      kind: 'audio',
      now: t0.add(const Duration(seconds: 1)),
    );
    index.touch(
      'c',
      sizeBytes: 100,
      kind: 'audio',
      now: t0.add(const Duration(seconds: 2)),
    );
    // 重新访问 a：它变成最新。
    index.touch(
      'a',
      sizeBytes: 100,
      kind: 'audio',
      now: t0.add(const Duration(seconds: 3)),
    );
    // 上限 200：需要淘汰 1 条，应删最旧的 b，而不是刚访问过的 a。
    final victims = index.victimsToFit(200);
    expect(victims, ['b']);
    index.dispose();
  });

  test('按 kind 汇总占用', () {
    final index = MediaCacheIndex(file);
    index.touch('a', sizeBytes: 10, kind: 'audio');
    index.touch('b', sizeBytes: 20, kind: 'audio');
    index.touch('c', sizeBytes: 30, kind: 'cover');
    expect(index.totalBytes(), 60);
    expect(index.totalBytes(kind: 'audio'), 30);
    expect(index.totalBytes(kind: 'cover'), 30);
    index.dispose();
  });

  test('索引持久化：重新加载后条目与顺序保留', () async {
    final index = MediaCacheIndex(file);
    final t0 = DateTime(2026, 1, 1, 10, 0, 0);
    index.touch('old', sizeBytes: 100, kind: 'audio', now: t0);
    index.touch(
      'new',
      sizeBytes: 100,
      kind: 'audio',
      now: t0.add(const Duration(seconds: 5)),
    );
    await index.flushNow();
    index.dispose();

    final loaded = await MediaCacheIndex.open(file);
    expect(loaded.count, 2);
    expect(loaded.entry('old')!.sizeBytes, 100);
    expect(loaded.victimsToFit(100), ['old']);
    loaded.dispose();
  });

  test('索引文件损坏时回退为空索引，不抛异常', () async {
    await file.writeAsString('{not-json');
    final loaded = await MediaCacheIndex.open(file);
    expect(loaded.count, 0);
    loaded.dispose();
  });
}
