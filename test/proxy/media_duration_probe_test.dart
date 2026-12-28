import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/playback/data/media_duration_probe.dart';

// ---------------------------------------------------------------------------
// 夹具构造工具
// ---------------------------------------------------------------------------

Uint8List _bytes(List<int> list) => Uint8List.fromList(list);

void _putU32BE(Uint8List b, int o, int v) {
  b[o] = (v >> 24) & 0xFF;
  b[o + 1] = (v >> 16) & 0xFF;
  b[o + 2] = (v >> 8) & 0xFF;
  b[o + 3] = v & 0xFF;
}

void _putU32LE(Uint8List b, int o, int v) {
  b[o] = v & 0xFF;
  b[o + 1] = (v >> 8) & 0xFF;
  b[o + 2] = (v >> 16) & 0xFF;
  b[o + 3] = (v >> 24) & 0xFF;
}

/// 构造 WAV：40 采样率 8000 Hz、16-bit 单声道 → byteRate=16000，data=32000 字节 → 2 秒。
Uint8List _wavFixture({
  int byteRate = 16000,
  int dataSize = 32000,
  bool includeData = true,
}) {
  final b = Uint8List(12 + 8 + 16 + 8 + (includeData ? dataSize : 0));
  var p = 0;
  void ascii(String s) {
    for (final c in s.codeUnits) {
      b[p++] = c;
    }
  }

  ascii('RIFF');
  _putU32LE(b, p, b.length - 8);
  p += 4;
  ascii('WAVE');
  ascii('fmt ');
  _putU32LE(b, p, 16);
  p += 4;
  b[p] = 1; // PCM
  b[p + 1] = 0;
  b[p + 2] = 1; // channels
  b[p + 3] = 0;
  _putU32LE(b, p + 4, 8000); // sampleRate
  _putU32LE(b, p + 8, byteRate);
  p += 12;
  b[p] = 1; // blockAlign
  b[p + 2] = 16; // bitsPerSample
  p += 4;
  ascii('data');
  _putU32LE(b, p, dataSize);
  return b;
}

/// 构造 FLAC：fLaC + STREAMINFO(34 字节载荷)；48 kHz、totalSamples=96000 → 2 秒。
Uint8List _flacFixture({int sampleRate = 48000, int totalSamples = 96000}) {
  final b = Uint8List(4 + 4 + 34);
  final magic = 'fLaC'.codeUnits;
  b.setAll(0, magic);
  b[4] = 0x80; // last-metadata-block + type 0 (STREAMINFO)
  b[5] = 0;
  b[6] = 0;
  b[7] = 34; // length
  // STREAMINFO 载荷从偏移 8 开始；min/max block、frame 共 10 字节留 0。
  final p = 8;
  // sampleRate(20) | channels-1(3) | bps-1(5) | totalSamples(36)
  // 第 10..12 字节：sampleRate 高 20 位
  b[p + 10] = (sampleRate >> 12) & 0xFF;
  b[p + 11] = (sampleRate >> 4) & 0xFF;
  b[p + 12] = ((sampleRate & 0x0F) << 4) | 0x02; // channels=3 → 0b001
  // totalSamples 是 36 位：高 4 位在 p+13 低半字节，后 4 字节在 p+14..p+17。
  b[p + 13] = (totalSamples >> 32) & 0x0F;
  b[p + 14] = (totalSamples >> 24) & 0xFF;
  b[p + 15] = (totalSamples >> 16) & 0xFF;
  b[p + 16] = (totalSamples >> 8) & 0xFF;
  b[p + 17] = totalSamples & 0xFF;
  return b;
}

/// 构造 MPEG1 Layer III 帧头（128 kbps、44100 Hz、立体声）。
List<int> _mp3FrameHeader() => const [0xFF, 0xFB, 0x90, 0x00];

/// 构造最小 M4A：ftyp + mdat(填充) + moov(mvhd)。
///
/// [timescale]=1000、[duration]=5000 → 5 秒。`moovSizeOverride` 可模拟
/// moov 在文件尾时的布局（mdat 在前、moov 在后）。
Uint8List _m4aFixture({
  int timescale = 1000,
  int duration = 5000,
  int mdatSize = 32,
  bool moovFirst = false,
}) {
  Uint8List box(String type, List<int> payload) {
    final out = Uint8List(8 + payload.length);
    _putU32BE(out, 0, out.length);
    out.setAll(4, type.codeUnits);
    out.setAll(8, payload);
    return out;
  }

  final ftyp = box('ftyp', 'M4A '.codeUnits + [0, 0, 0, 0]);
  final mdat = box('mdat', List<int>.filled(mdatSize, 0xAA));
  final mvhd = Uint8List(100);
  _putU32BE(mvhd, 0, 0); // version 0 + flags
  _putU32BE(mvhd, 12, timescale);
  _putU32BE(mvhd, 16, duration);
  final moov = box('moov', box('mvhd', mvhd));
  final parts = moovFirst ? [ftyp, moov, mdat] : [ftyp, mdat, moov];
  final total = parts.fold<int>(0, (n, p) => n + p.length);
  final out = Uint8List(total);
  var offset = 0;
  for (final p in parts) {
    out.setAll(offset, p);
    offset += p.length;
  }
  return out;
}

/// 构造一页 Ogg（单段，载荷足够小）。
Uint8List _oggPage({
  required int serial,
  required Uint8List payload,
  int granuleLo = 0,
  int granuleHi = 0,
  bool bos = false,
}) {
  final out = Uint8List(27 + 1 + payload.length);
  out.setAll(0, 'OggS'.codeUnits);
  out[4] = 0; // version
  out[5] = bos ? 0x02 : 0x00; // headerType
  // granule position（8 字节小端）
  for (var i = 0; i < 4; i++) {
    out[6 + i] = (granuleLo >> (8 * i)) & 0xFF;
    out[10 + i] = (granuleHi >> (8 * i)) & 0xFF;
  }
  _putU32LE(out, 14, serial);
  _putU32LE(out, 18, 1); // page sequence
  out[26] = 1; // 1 segment
  out[27] = payload.length;
  out.setAll(28, payload);
  return out;
}

Uint8List _opusFixture({int serial = 0x1234, int granule = 96000}) {
  final head = _oggPage(
    serial: serial,
    payload: _bytes('OpusHead'.codeUnits + List<int>.filled(11, 0)),
    bos: true,
  );
  final tail = _oggPage(
    serial: serial,
    payload: _bytes([1, 2, 3]),
    granuleLo: granule,
  );
  final out = Uint8List(head.length + tail.length);
  out.setAll(0, head);
  out.setAll(head.length, tail);
  return out;
}

Uint8List _vorbisFixture({
  int serial = 0x5678,
  int sampleRate = 44100,
  int granule = 88200,
}) {
  final id = Uint8List(30);
  id[0] = 1;
  id.setAll(1, 'vorbis'.codeUnits);
  _putU32LE(id, 12, sampleRate);
  final head = _oggPage(serial: serial, payload: id, bos: true);
  final tail = _oggPage(
    serial: serial,
    payload: _bytes([1, 2, 3]),
    granuleLo: granule,
  );
  final out = Uint8List(head.length + tail.length);
  out.setAll(0, head);
  out.setAll(head.length, tail);
  return out;
}

void main() {
  group('WAV 时长解析', () {
    test('fmt byteRate + data 大小', () {
      final wav = _wavFixture(byteRate: 16000, dataSize: 32000);
      final d = parseDurationFromBytes(wav);
      expect(d, const Duration(seconds: 2));
    });

    test('data 在 fmt 之前也能解析', () {
      // 合法布局：RIFF/WAVE + data(含 32000 字节数据) + fmt。
      final dataSize = 32000;
      final b = Uint8List(12 + 8 + dataSize + 8 + 16);
      var p = 0;
      void ascii(String s) {
        for (final c in s.codeUnits) {
          b[p++] = c;
        }
      }

      ascii('RIFF');
      _putU32LE(b, p, b.length - 8);
      p += 4;
      ascii('WAVE');
      ascii('data');
      _putU32LE(b, p, dataSize);
      p += 4 + dataSize;
      ascii('fmt ');
      _putU32LE(b, p, 16);
      p += 4;
      b[p] = 1;
      b[p + 2] = 1;
      _putU32LE(b, p + 4, 8000);
      _putU32LE(b, p + 8, 16000);
      final d = parseDurationFromBytes(b);
      expect(d, const Duration(seconds: 2));
    });

    test('数据不足 / 非 WAV 返回 null', () {
      expect(parseDurationFromBytes(_bytes([])), isNull);
      expect(parseDurationFromBytes(_bytes('RIFF'.codeUnits)), isNull);
      expect(
        parseDurationFromBytes(_bytes('RIFF\x00\x00\x00\x00WAVE'.codeUnits)),
        isNull,
      );
    });
  });

  group('FLAC 时长解析', () {
    test('STREAMINFO sampleRate + totalSamples', () {
      final flac = _flacFixture(sampleRate: 48000, totalSamples: 96000);
      expect(parseDurationFromBytes(flac), const Duration(seconds: 2));
    });

    test('ID3v2 套壳 FLAC 仍能解析', () {
      // ID3v2 头（10 字节）+ 0 字节标签体 + FLAC 数据。
      final id3 = _bytes([
        0x49,
        0x44,
        0x33,
        0x03,
        0x00,
        0x00,
        0x00,
        0x00,
        0x00,
        0x00,
      ]);
      final flac = _flacFixture(sampleRate: 44100, totalSamples: 88200);
      final wrapped = Uint8List(id3.length + flac.length);
      wrapped.setAll(0, id3);
      wrapped.setAll(id3.length, flac);
      expect(parseDurationFromBytes(wrapped), const Duration(seconds: 2));
    });

    test('totalSamples 为 0 或损坏返回 null', () {
      expect(parseDurationFromBytes(_flacFixture(totalSamples: 0)), isNull);
      final truncated = _bytes(_flacFixture().sublist(0, 20));
      expect(parseDurationFromBytes(truncated), isNull);
    });
  });

  group('MP3 时长解析', () {
    test('无 Xing 头按文件长度 / 比特率做 CBR 估算', () {
      // MPEG1 Layer III、128 kbps、44100 Hz：frameSize = 144*128000/44100 ≈ 417 字节。
      // 100 帧左右 → 用纯长度估算，约 totalBytes*8/128000 秒。
      final frameSize = 144 * 128000 ~/ 44100; // 417
      final totalBytes = frameSize * 1000;
      final head = Uint8List(4096);
      head.setAll(0, _mp3FrameHeader());
      final d = parseDurationFromBytes(head, totalLength: totalBytes);
      expect(d, isNotNull);
      // 允许估算误差：1000 帧约 48000*1000/44100 ≈ 1088s。
      expect(d!.inMilliseconds, closeTo(totalBytes * 8 * 1000 / 128000, 100));
    });

    test('ID3v2 套壳 MP3 跳过标签后解析', () {
      final tagBody = 200;
      final id3 = Uint8List(10 + tagBody);
      id3.setAll(0, [0x49, 0x44, 0x33, 0x03, 0x00, 0x00]);
      id3[6] = (tagBody >> 21) & 0x7F;
      id3[7] = (tagBody >> 14) & 0x7F;
      id3[8] = (tagBody >> 7) & 0x7F;
      id3[9] = tagBody & 0x7F;
      final frame = _bytes(_mp3FrameHeader() + List<int>.filled(413, 0));
      final full = Uint8List(id3.length + frame.length);
      full.setAll(0, id3);
      full.setAll(id3.length, frame);
      final d = parseDurationFromBytes(full);
      expect(d, isNotNull);
      expect(d!.inMilliseconds, greaterThan(0));
    });

    test('Xing/Info 帧数优先于文件长度估算', () {
      // 帧头 + side info 32 字节后放 Info 标签：flags=0x01，frames=1000。
      final sideInfo = 32;
      final xingOffset = 4 + sideInfo;
      final b = Uint8List(4096);
      b.setAll(0, _mp3FrameHeader());
      b.setAll(xingOffset, 'Info'.codeUnits);
      _putU32BE(b, xingOffset + 4, 0x01);
      _putU32BE(b, xingOffset + 8, 1000);
      // 故意给一个不能整除的 totalLength，确保优先用帧数：
      // 1000 帧 * 1152 采样 / 44100 ≈ 26.12 秒。
      final d = parseDurationFromBytes(b, totalLength: 200000);
      expect(d, isNotNull);
      expect(d!.inMilliseconds, closeTo(1000 * 1152 * 1000 / 44100, 2));
    });

    test('非帧头 / 空数据返回 null 不抛异常', () {
      expect(parseDurationFromBytes(_bytes([])), isNull);
      expect(parseDurationFromBytes(_bytes(List<int>.filled(64, 0))), isNull);
      expect(
        parseDurationFromBytes(_bytes([0xFF, 0xFF, 0xFF, 0xFF, 0, 0])),
        isNull,
      );
    });
  });

  group('M4A/MP4 时长解析', () {
    test('mvhd timescale + duration', () {
      final m4a = _m4aFixture(timescale: 1000, duration: 5000);
      expect(parseDurationFromBytes(m4a), const Duration(seconds: 5));
    });

    test('moov 在文件尾部同样能解析', () {
      final m4a = _m4aFixture(
        timescale: 44100,
        duration: 44100 * 3,
        mdatSize: 64,
        moovFirst: false,
      );
      expect(parseDurationFromBytes(m4a), const Duration(seconds: 3));
    });

    test('损坏 box / 空数据返回 null', () {
      expect(parseDurationFromBytes(_bytes([])), isNull);
      // 声明 box 大小远大于字节长度。
      final bad = Uint8List(16);
      _putU32BE(bad, 0, 0x7FFFFFFF);
      bad.setAll(4, 'moov'.codeUnits);
      expect(parseDurationFromBytes(bad), isNull);
      // mvex 等非 moov box 不导致异常。
      final ftypOnly = _bytes([
        0,
        0,
        0,
        16,
        ...'ftypM4A '.codeUnits,
        0,
        0,
        0,
        0,
      ]);
      expect(parseDurationFromBytes(ftypOnly), isNull);
    });

    test('mvhd version 1（64 位 duration）', () {
      // 手工构造一个 version=1 的 mvhd。
      final mvhd = Uint8List(112);
      mvhd[0] = 1; // version 1
      _putU32BE(mvhd, 20, 1000); // timescale
      // duration 64-bit = 4000，放偏移 24..31（高 4 字节为 0）
      _putU32BE(mvhd, 28, 4000);
      final box = Uint8List(8 + mvhd.length);
      _putU32BE(box, 0, box.length);
      box.setAll(4, 'mvhd'.codeUnits);
      box.setAll(8, mvhd);
      final moov = Uint8List(8 + box.length);
      _putU32BE(moov, 0, moov.length);
      moov.setAll(4, 'moov'.codeUnits);
      moov.setAll(8, box);
      final full = Uint8List(8);
      _putU32BE(full, 0, 8);
      full.setAll(4, 'free'.codeUnits);
      final out = Uint8List(full.length + moov.length);
      out.setAll(0, full);
      out.setAll(full.length, moov);
      expect(parseDurationFromBytes(out), const Duration(seconds: 4));
    });
  });

  group('OGG / Opus / Vorbis 时长解析', () {
    test('Opus 固定 48 kHz，按尾页 granule 计算', () {
      final ogg = _opusFixture(granule: 96000);
      expect(parseDurationFromBytes(ogg), const Duration(seconds: 2));
    });

    test('Vorbis 从 identification header 取采样率', () {
      final ogg = _vorbisFixture(sampleRate: 44100, granule: 88200);
      expect(parseDurationFromBytes(ogg), const Duration(seconds: 2));
    });

    test('损坏 / 不完整数据返回 null', () {
      expect(parseDurationFromBytes(_bytes('OggS'.codeUnits)), isNull);
      expect(parseDurationFromBytes(_bytes(List<int>.filled(64, 0))), isNull);
      // 只有首页没有尾页：无法拿到 granule。
      final headOnly = _oggPage(
        serial: 1,
        payload: _bytes('OpusHead'.codeUnits + List<int>.filled(11, 0)),
        bos: true,
      );
      expect(parseDurationFromBytes(headOnly), isNull);
    });
  });

  group('文件入口 probeAudioDuration', () {
    late Directory tmp;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('pomelo_duration_probe');
    });

    tearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    test('读取 WAV 与 M4A（moov 在尾部）文件时长', () async {
      final wavFile = File('${tmp.path}/a.wav');
      await wavFile.writeAsBytes(_wavFixture());
      expect(await probeAudioDuration(wavFile), const Duration(seconds: 2));

      final m4aFile = File('${tmp.path}/a.m4a');
      await m4aFile.writeAsBytes(
        _m4aFixture(timescale: 1000, duration: 7000, moovFirst: false),
      );
      expect(await probeAudioDuration(m4aFile), const Duration(seconds: 7));
    });

    test('不存在 / 空文件 / 非音频文件返回 null', () async {
      expect(await probeAudioDuration(File('${tmp.path}/missing.mp3')), isNull);
      final empty = File('${tmp.path}/empty.bin');
      await empty.writeAsBytes(const []);
      expect(await probeAudioDuration(empty), isNull);

      final junk = File('${tmp.path}/junk.mp3');
      await junk.writeAsBytes(List<int>.filled(256, 0x5A));
      expect(await probeAudioDuration(junk), isNull);
    });

    test('大文件 MOOV 在尾部时只读头尾，无需整文件载入', () async {
      // mdat 放 4 MB 填充，MOOV 在最后；若整文件读入会很慢，
      // 这里验证仍能正确解析出时长。
      final file = File('${tmp.path}/big.m4a');
      await file.writeAsBytes(
        _m4aFixture(
          timescale: 1000,
          duration: 12345,
          mdatSize: 4 * 1024 * 1024,
          moovFirst: false,
        ),
      );
      expect(
        await probeAudioDuration(file),
        const Duration(milliseconds: 12345),
      );
    });
  });
}
