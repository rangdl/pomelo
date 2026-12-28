import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/search/domain/aggregate_search.dart';

/// 聚合搜索并发执行器：并发上限、顺序稳定、超时/异常容错。
void main() {
  test('按任务顺序返回，并发数不超过上限', () async {
    var active = 0;
    var maxActive = 0;
    final completers = <Completer<SourceSearchPage>>[];

    final tasks = <SourceSearchTask>[
      for (var i = 0; i < 5; i++)
        SourceSearchTask(
          sourceId: 's$i',
          sourceName: '源$i',
          search: () {
            active++;
            if (active > maxActive) maxActive = active;
            final completer = Completer<SourceSearchPage>();
            completers.add(completer);
            return completer.future.whenComplete(() => active--);
          },
        ),
    ];

    final future = runAggregateSearch(tasks, maxConcurrency: 2);
    // 让前两个任务先启动。
    await Future<void>.delayed(Duration.zero);
    expect(completers, hasLength(2));
    expect(maxActive, 2);

    // 逐个放行，直到全部完成（每次放行后最多再启动一个）。
    var released = 0;
    while (released < tasks.length) {
      if (completers.length > released) {
        completers[released].complete(
          SourceSearchPage(items: ['item-$released'], isEnd: true),
        );
        released++;
        await Future<void>.delayed(Duration.zero);
      } else {
        await Future<void>.delayed(Duration.zero);
      }
      expect(maxActive, lessThanOrEqualTo(2));
    }

    final outcomes = await future;
    expect(outcomes.map((o) => o.sourceId).toList(), [
      's0',
      's1',
      's2',
      's3',
      's4',
    ]);
    expect(outcomes.every((o) => o.ok), isTrue);
    expect(outcomes.first.page!.items, ['item-0']);
  });

  test('单个音源超时不影响其它音源', () async {
    final outcomes = await runAggregateSearch([
      SourceSearchTask(
        sourceId: 'slow',
        sourceName: '慢音源',
        search: () => Completer<SourceSearchPage>().future,
      ),
      SourceSearchTask(
        sourceId: 'ok',
        sourceName: '正常音源',
        search: () async => const SourceSearchPage(items: ['ok'], isEnd: true),
      ),
    ], timeout: const Duration(milliseconds: 20));

    expect(outcomes, hasLength(2));
    expect(outcomes[0].sourceId, 'slow');
    expect(outcomes[0].ok, isFalse);
    expect(outcomes[0].timedOut, isTrue);
    expect(outcomes[0].error, '请求超时');
    expect(outcomes[1].ok, isTrue);
    expect(outcomes[1].page!.items, ['ok']);
  });

  test('单个音源抛异常不拖垮整体', () async {
    final outcomes = await runAggregateSearch([
      SourceSearchTask(
        sourceId: 'bad',
        sourceName: '坏音源',
        search: () async => throw StateError('插件崩溃'),
      ),
      SourceSearchTask(
        sourceId: 'ok',
        sourceName: '正常音源',
        search: () async => const SourceSearchPage(items: ['ok'], isEnd: false),
      ),
    ]);

    expect(outcomes[0].ok, isFalse);
    expect(outcomes[0].timedOut, isFalse);
    expect('${outcomes[0].error}', contains('插件崩溃'));
    expect(outcomes[1].ok, isTrue);
    expect(outcomes[1].page!.isEnd, isFalse);
  });

  test('空任务列表直接返回空', () async {
    expect(await runAggregateSearch(const []), isEmpty);
  });
}
