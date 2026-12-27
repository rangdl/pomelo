import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/playback/data/audio_filter_probe.dart';

/// 假的 mpv af 属性：可模拟「写不生效」与读写抛错。
class _FakeAf {
  _FakeAf([this.value = '']);

  String value;

  /// 为 true 时写入被静默忽略（mpv 缺滤镜时的表现）。
  bool ignoreWrites = false;

  /// 为 true 时写探针抛异常（模拟属性不可写）。
  bool throwOnWrite = false;

  /// 为 true 时读属性抛异常。
  bool throwOnRead = false;

  final List<String> writes = [];

  Future<String> read() async {
    if (throwOnRead) throw StateError('read failed');
    return value;
  }

  Future<void> write(String af) async {
    writes.add(af);
    if (throwOnWrite && af.contains('equalizer')) {
      throw StateError('write failed');
    }
    if (ignoreWrites) return;
    value = af;
  }
}

void main() {
  test('滤镜可用：写入读回变化判为支持，且恢复原值', () async {
    final af = _FakeAf('scaletempo');
    var unchangedCalled = false;
    final result = await probeAudioFilter(
      readAf: af.read,
      writeAf: af.write,
      probeAf: 'lavfi=[equalizer=f=1000:t=q:w=1:g=0.1]',
      missingReason: '缺滤镜',
      onReadBackUnchanged: (_, _) => unchangedCalled = true,
    );
    expect(result.isSupported, isTrue);
    expect(unchangedCalled, isFalse);
    // 先写探针、再恢复原值。
    expect(af.writes, ['lavfi=[equalizer=f=1000:t=q:w=1:g=0.1]', 'scaletempo']);
    expect(af.value, 'scaletempo');
  });

  test('写入未生效（读回未变）：判为不支持并带上原因', () async {
    final af = _FakeAf('')..ignoreWrites = true;
    String? seenBefore;
    String? seenAfter;
    final result = await probeAudioFilter(
      readAf: af.read,
      writeAf: af.write,
      probeAf: 'lavfi=[dynaudnorm]',
      missingReason: '缺 dynaudnorm',
      onReadBackUnchanged: (before, after) {
        seenBefore = before;
        seenAfter = after;
      },
    );
    expect(result.support, EqualizerSupport.unsupported);
    expect(result.reason, '缺 dynaudnorm');
    expect(seenBefore, '');
    expect(seenAfter, '');
    // 恢复仍然执行了。
    expect(af.writes.last, '');
  });

  test('写入后读回为空也判为不支持（原值非空时被清空的情况不算写成功）', () async {
    // 初始有值，探针写进去后又变回空（模拟写失败把 af 清掉）。
    var calls = 0;
    final result = await probeAudioFilter(
      readAf: () async {
        calls++;
        return calls == 1 ? 'old' : '';
      },
      writeAf: (_) async {},
      probeAf: 'lavfi=[dynaudnorm]',
      missingReason: '缺 dynaudnorm',
    );
    expect(result.support, EqualizerSupport.unsupported);
    expect(result.reason, '缺 dynaudnorm');
  });

  test('读取 af 抛异常：返回不支持并说明原因', () async {
    final af = _FakeAf()..throwOnRead = true;
    final result = await probeAudioFilter(
      readAf: af.read,
      writeAf: af.write,
      probeAf: 'lavfi=[dynaudnorm]',
      missingReason: '缺 dynaudnorm',
    );
    expect(result.support, EqualizerSupport.unsupported);
    expect(result.reason, contains('读取音频滤镜失败'));
    // 读都失败了就不该再去写探针。
    expect(af.writes, isEmpty);
  });

  test('写探针抛异常：返回不支持，并仍然尝试恢复原值', () async {
    final af = _FakeAf('old')..throwOnWrite = true;
    final result = await probeAudioFilter(
      readAf: af.read,
      writeAf: af.write,
      probeAf: 'lavfi=[equalizer=f=1000]',
      missingReason: '缺滤镜',
    );
    expect(result.support, EqualizerSupport.unsupported);
    expect(result.reason, contains('写入音频滤镜失败'));
    // 探针写失败后仍把原值写回去。
    expect(af.writes.last, 'old');
  });

  test('恢复原值失败不影响探测结论', () async {
    final af = _FakeAf('');
    var writes = 0;
    final result = await probeAudioFilter(
      readAf: af.read,
      writeAf: (v) async {
        writes++;
        if (writes == 1) {
          af.value = v;
          return;
        }
        throw StateError('restore failed');
      },
      probeAf: 'lavfi=[dynaudnorm]',
      missingReason: '缺 dynaudnorm',
    );
    expect(result.isSupported, isTrue);
  });
}
