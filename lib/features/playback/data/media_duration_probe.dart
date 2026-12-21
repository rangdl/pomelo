/// 音频容器时长探测（纯 Dart，仅依赖 dart:io / dart:typed_data）。
///
/// 本地代理与缓存索引用它解析音频的真实时长，不依赖播放器或 ffmpeg。
/// 只读取格式需要的头 / 尾字节，避免把大文件整份读入内存。支持：
/// - MP3：跳过 ID3v2，解析首个 MPEG 帧头；优先用 Xing/Info/VBRI 帧数，
///   没有时按文件长度 / 比特率做 CBR 估算；
/// - FLAC：`fLaC` + STREAMINFO（sampleRate、totalSamples）；
/// - M4A / MP4：遍历 box 找 `moov` → `mvhd`（`moov` 可在文件尾部，按需 seek）；
/// - OGG / Opus / Vorbis：首页取采样率，末页取 granule position；
/// - WAV：RIFF/WAVE 的 `fmt `（byteRate）与 `data` 块大小。
///
/// 数据不足、损坏或不支持的格式一律返回 null，不抛异常。
library;

import 'dart:io';
import 'dart:typed_data';

/// 读取文件头 / 尾的最大字节数；足以覆盖常见元数据与末页。
const int _headReadBytes = 64 * 1024;
const int _tailReadBytes = 64 * 1024;

/// 扫描 MP3 帧同步的最大字节数（跳过 ID3 后的填充垃圾）。
const int _mp3SyncScanBytes = 4096;

/// 防御性循环上限，避免异常容器数据导致死循环。
const int _maxChunks = 4096;
const int _maxMp4Boxes = 4096;

const List<int> _flacMagic = [0x66, 0x4C, 0x61, 0x43]; // fLaC
const List<int> _riffMagic = [0x52, 0x49, 0x46, 0x46]; // RIFF
const List<int> _waveMagic = [0x57, 0x41, 0x56, 0x45]; // WAVE
const List<int> _oggMagic = [0x4F, 0x67, 0x67, 0x53]; // OggS

/// 从字节解析音频容器时长。
///
/// [bytes] 可以是完整文件，也可以只是文件头（或头 + 尾）片段；只提供部分
/// 数据时，可用 [totalLength] 传入文件总长度，供 MP3 CBR 估算与 WAV 未知
/// `data` 大小时使用。解析不出或数据损坏时返回 null，不抛异常。
Duration? parseDurationFromBytes(
  Uint8List bytes, {
  String? mimeHint,
  int? totalLength,
}) {
  try {
    if (bytes.isEmpty) return null;
    final effectiveTotal = totalLength ?? bytes.length;
    if (effectiveTotal <= 0) return null;

    // 跳过 ID3v2 套壳：服务端常给 FLAC 等格式套 ID3 头，真正标识在标签后。
    var audioStart = 0;
    final id3 = _id3TagLength(bytes);
    if (id3 != null) {
      if (id3 >= effectiveTotal || id3 > bytes.length) return null;
      audioStart = id3;
    }
    final data = _slice(bytes, audioStart);
    final audioTotal = effectiveTotal - audioStart;
    if (data.isEmpty || audioTotal <= 0) return null;

    final hint = _normalizeMimeHint(mimeHint);

    if (_matches(data, 0, _flacMagic)) {
      final flac = _parseFlac(data, 0);
      if (flac != null) return flac;
    }
    if (data.length >= 12 &&
        _matches(data, 0, _riffMagic) &&
        _matches(data, 8, _waveMagic)) {
      final wav = _parseWavBytes(data, 0, totalLength: audioTotal);
      if (wav != null) return wav;
    }
    if (_matches(data, 0, _oggMagic)) {
      final first = _parseOggFirstPage(data, 0);
      if (first != null) {
        final ogg = _parseOggTail(data, first: first);
        if (ogg != null) return ogg;
      }
    }
    if (_looksLikeMp4(data, 0) || _isMp4Hint(hint)) {
      final mp4 = _parseMp4Bytes(data, 0);
      if (mp4 != null) return mp4;
    }

    final mp3 = _parseMp3(data, startIndex: 0, totalAudioBytes: audioTotal);
    if (mp3 != null) return mp3;
    return null;
  } catch (_) {
    return null;
  }
}

/// 探测音频文件的容器时长。
///
/// 只读取格式需要的头 / 尾字节与必要的 box 头，不会整文件读入。文件不存在、
/// 无权限、数据损坏或格式不支持时返回 null，不抛异常。
Future<Duration?> probeAudioDuration(File file, {String? mimeHint}) async {
  RandomAccessFile? raf;
  try {
    if (!await file.exists()) return null;
    final length = await file.length();
    if (length <= 0) return null;
    raf = await file.open(mode: FileMode.read);
    return await _probeOpenFile(raf, length, mimeHint: mimeHint);
  } catch (_) {
    return null;
  } finally {
    try {
      await raf?.close();
    } catch (_) {
      // 忽略关闭异常。
    }
  }
}

// ---------------------------------------------------------------------------
// 文件探测分派
// ---------------------------------------------------------------------------

Future<Duration?> _probeOpenFile(
  RandomAccessFile raf,
  int fileLength, {
  String? mimeHint,
}) async {
  // 1) 读头部识别并跳过 ID3v2 套壳。
  var audioStart = 0;
  var head = await _readAt(raf, 0, 16);
  final id3Len = _id3TagLength(head);
  if (id3Len != null) {
    if (id3Len <= 0 || id3Len >= fileLength) return null;
    audioStart = id3Len;
    head = await _readAt(raf, audioStart, 16);
  }
  if (head.isEmpty) return null;
  final hint = _normalizeMimeHint(mimeHint);

  // 2) 按头部魔数分派。
  if (_matches(head, 0, _flacMagic)) {
    final bytes = await _readAt(raf, audioStart, 42);
    final flac = _parseFlac(bytes, 0);
    if (flac != null) return flac;
  }
  if (_matches(head, 0, _riffMagic) &&
      head.length >= 12 &&
      _matches(head, 8, _waveMagic)) {
    final wav = await _probeWavFile(raf, fileLength, startOffset: audioStart);
    if (wav != null) return wav;
  }
  if (_matches(head, 0, _oggMagic)) {
    final headBytes = await _readAt(raf, audioStart, _headReadBytes);
    final first = _parseOggFirstPage(headBytes, 0);
    if (first != null) {
      final tailStart = fileLength > _tailReadBytes
          ? fileLength - _tailReadBytes
          : 0;
      final tailBytes = await _readAt(raf, tailStart, fileLength - tailStart);
      final ogg = _parseOggTail(tailBytes, first: first);
      if (ogg != null) return ogg;
    }
  }
  if (_looksLikeMp4(head, 0) || _isMp4Hint(hint)) {
    final mp4 = await _probeMp4File(raf, fileLength, startOffset: audioStart);
    if (mp4 != null) return mp4;
  }

  // 3) MP3：读头部一段找帧同步（Xing 头与 CBR 估算都在头部）。
  final mp3Head = await _readAt(raf, audioStart, _headReadBytes);
  final totalAudioBytes = fileLength - audioStart;
  final mp3 = _parseMp3(
    mp3Head,
    startIndex: 0,
    totalAudioBytes: totalAudioBytes,
  );
  if (mp3 != null) return mp3;
  return null;
}

// ---------------------------------------------------------------------------
// 通用工具
// ---------------------------------------------------------------------------

Uint8List _slice(Uint8List bytes, int start, [int? end]) {
  final stop = end ?? bytes.length;
  final len = stop - start;
  if (len <= 0) return Uint8List(0);
  if (start == 0 && stop == bytes.length) return bytes;
  return Uint8List.view(bytes.buffer, bytes.offsetInBytes + start, len);
}

bool _matches(Uint8List bytes, int offset, List<int> magic) {
  if (offset < 0 || offset + magic.length > bytes.length) return false;
  for (var i = 0; i < magic.length; i++) {
    if (bytes[offset + i] != magic[i]) return false;
  }
  return true;
}

Future<Uint8List> _readAt(RandomAccessFile raf, int offset, int count) async {
  if (offset < 0 || count <= 0) return Uint8List(0);
  await raf.setPosition(offset);
  return raf.read(count);
}

int _u32BE(Uint8List b, int o) =>
    (b[o] << 24) | (b[o + 1] << 16) | (b[o + 2] << 8) | b[o + 3];

int _u32LE(Uint8List b, int o) =>
    b[o] | (b[o + 1] << 8) | (b[o + 2] << 16) | (b[o + 3] << 24);

int _u64BE(Uint8List b, int o) => (_u32BE(b, o) << 32) | _u32BE(b, o + 4);

/// 64 位有符号小端整数（OGG granule position 可能是 -1）。
int _s64LE(Uint8List b, int o) {
  final lo = _u32LE(b, o);
  final rawHi = _u32LE(b, o + 4);
  final hi = (rawHi & 0x80000000) != 0 ? rawHi - 0x100000000 : rawHi;
  return (hi << 32) | lo;
}

Duration? _durationFromMicros(int micros) {
  if (micros <= 0) return null;
  return Duration(microseconds: micros);
}

String _normalizeMimeHint(String? mimeHint) {
  if (mimeHint == null) return '';
  final lower = mimeHint.split(';').first.trim().toLowerCase();
  return lower;
}

bool _isMp4Hint(String hint) =>
    hint == 'audio/mp4' ||
    hint == 'audio/m4a' ||
    hint == 'audio/x-m4a' ||
    hint == 'video/mp4' ||
    hint == 'application/mp4';

bool _looksLikeMp4(Uint8List bytes, int offset) {
  if (offset < 0 || offset + 8 > bytes.length) return false;
  final type = String.fromCharCodes(bytes, offset + 4, offset + 8);
  if (type != 'ftyp' &&
      type != 'moov' &&
      type != 'mdat' &&
      type != 'free' &&
      type != 'skip' &&
      type != 'wide' &&
      type != 'styp') {
    return false;
  }
  final size = _u32BE(bytes, offset);
  return size == 0 || size == 1 || size >= 8;
}

/// ID3v2 标签总字节数（含 10 字节头）；不是 ID3 或数据不足返回 null。
///
/// 与 `media_proxy_http_utils.dart` 的 `id3TagLength` 同一套 synchsafe 规则，
/// 这里独立实现以免探测模块反向依赖代理 HTTP 工具。
int? _id3TagLength(Uint8List bytes) {
  if (bytes.length < 10) return null;
  if (bytes[0] != 0x49 || bytes[1] != 0x44 || bytes[2] != 0x33) return null;
  final size =
      ((bytes[6] & 0x7F) << 21) |
      ((bytes[7] & 0x7F) << 14) |
      ((bytes[8] & 0x7F) << 7) |
      (bytes[9] & 0x7F);
  // footer 标志（ID3v2.4 第 5 字节 bit4）会让真实标签体多 10 字节。
  final hasFooter = (bytes[5] & 0x10) != 0;
  return 10 + size + (hasFooter ? 10 : 0);
}

// ---------------------------------------------------------------------------
// MP3
// ---------------------------------------------------------------------------

const List<int> _mpeg1L1Bitrates = [
  0,
  32,
  64,
  96,
  128,
  160,
  192,
  224,
  256,
  288,
  320,
  352,
  384,
  416,
  448,
];
const List<int> _mpeg1L2Bitrates = [
  0,
  32,
  48,
  56,
  64,
  80,
  96,
  112,
  128,
  160,
  192,
  224,
  256,
  320,
  384,
];
const List<int> _mpeg1L3Bitrates = [
  0,
  32,
  40,
  48,
  56,
  64,
  80,
  96,
  112,
  128,
  160,
  192,
  224,
  256,
  320,
];
const List<int> _mpeg2L1Bitrates = [
  0,
  32,
  48,
  56,
  64,
  80,
  96,
  112,
  128,
  144,
  160,
  176,
  192,
  224,
  256,
];
const List<int> _mpeg2L2L3Bitrates = [
  0,
  8,
  16,
  24,
  32,
  40,
  48,
  56,
  64,
  80,
  96,
  112,
  128,
  144,
  160,
];

class _MpegFrameHeader {
  const _MpegFrameHeader({
    required this.versionBits,
    required this.layer,
    required this.bitrateKbps,
    required this.sampleRate,
    required this.samplesPerFrame,
    required this.channelMode,
    required this.padding,
  });

  /// `b1 >> 3 & 0x03`：3=MPEG1，2=MPEG2，0=MPEG2.5。
  final int versionBits;

  /// `b1 >> 1 & 0x03`：1=Layer III，2=Layer II，3=Layer I。
  final int layer;
  final int bitrateKbps;
  final int sampleRate;
  final int samplesPerFrame;
  final int channelMode;
  final int padding;

  bool get isMono => channelMode == 3;
  bool get isMpeg1 => versionBits == 3;

  /// Xing/Info 头相对于帧头之后要跳过的 side info 字节数。
  int get sideInfoBytes {
    if (isMpeg1) return isMono ? 17 : 32;
    return isMono ? 9 : 17;
  }

  int get frameSizeBytes {
    if (layer == 3) {
      // Layer I：帧长以 4 字节为单位。
      return ((12 * bitrateKbps * 1000 ~/ sampleRate) + padding) * 4;
    }
    return samplesPerFrame * bitrateKbps * 1000 ~/ (8 * sampleRate) + padding;
  }
}

_MpegFrameHeader? _mpegFrameHeader(Uint8List bytes, int offset) {
  if (offset < 0 || offset + 4 > bytes.length) return null;
  if (bytes[offset] != 0xFF || (bytes[offset + 1] & 0xE0) != 0xE0) return null;
  final versionBits = (bytes[offset + 1] >> 3) & 0x03;
  if (versionBits == 1) return null; // 保留版本
  final layer = (bytes[offset + 1] >> 1) & 0x03;
  if (layer == 0) return null; // 保留层
  final bitrateIndex = (bytes[offset + 2] >> 4) & 0x0F;
  if (bitrateIndex == 0 || bitrateIndex == 15) return null;
  final sampleRateIndex = (bytes[offset + 2] >> 2) & 0x03;
  if (sampleRateIndex == 3) return null;

  final isMpeg1 = versionBits == 3;
  final int bitrate;
  if (layer == 3) {
    bitrate = (isMpeg1 ? _mpeg1L1Bitrates : _mpeg2L1Bitrates)[bitrateIndex];
  } else if (layer == 2) {
    bitrate = (isMpeg1 ? _mpeg1L2Bitrates : _mpeg2L2L3Bitrates)[bitrateIndex];
  } else {
    bitrate = (isMpeg1 ? _mpeg1L3Bitrates : _mpeg2L2L3Bitrates)[bitrateIndex];
  }
  if (bitrate <= 0) return null;

  final sampleRate = switch (versionBits) {
    3 => const [44100, 48000, 32000][sampleRateIndex],
    2 => const [22050, 24000, 16000][sampleRateIndex],
    _ => const [11025, 12000, 8000][sampleRateIndex],
  };
  final samplesPerFrame = switch (layer) {
    3 => 384,
    2 => 1152,
    _ => isMpeg1 ? 1152 : 576,
  };
  final channelMode = (bytes[offset + 3] >> 6) & 0x03;
  final padding = (bytes[offset + 2] >> 1) & 0x01;
  return _MpegFrameHeader(
    versionBits: versionBits,
    layer: layer,
    bitrateKbps: bitrate,
    sampleRate: sampleRate,
    samplesPerFrame: samplesPerFrame,
    channelMode: channelMode,
    padding: padding,
  );
}

Duration? _parseMp3(
  Uint8List bytes, {
  required int startIndex,
  required int totalAudioBytes,
}) {
  if (startIndex < 0 || startIndex >= bytes.length || totalAudioBytes <= 0) {
    return null;
  }
  final scanEnd = startIndex + _mp3SyncScanBytes < bytes.length
      ? startIndex + _mp3SyncScanBytes
      : bytes.length;
  int? frameOffset;
  _MpegFrameHeader? header;
  for (var i = startIndex; i + 4 <= scanEnd; i++) {
    if (bytes[i] != 0xFF) continue;
    final candidate = _mpegFrameHeader(bytes, i);
    if (candidate == null) continue;
    frameOffset = i;
    header = candidate;
    break;
  }
  if (frameOffset == null || header == null) return null;

  // 优先用 Xing / Info / VBRI 帧数（VBR 与带准确帧数的 CBR 都更可靠）。
  final xing = _parseXing(
    bytes,
    frameOffset + 4 + header.sideInfoBytes,
    header,
  );
  if (xing != null) return xing;
  final vbri = _parseVbri(bytes, frameOffset + 36, header);
  if (vbri != null) return vbri;

  // 没有帧数信息：按文件长度 / 比特率估算 CBR 时长。
  final frameSize = header.frameSizeBytes;
  if (frameSize <= 0) return null;
  final offsetInAudio = frameOffset - startIndex;
  final dataBytes = totalAudioBytes - offsetInAudio;
  if (dataBytes <= 0) return null;
  final micros =
      dataBytes *
      8 *
      Duration.microsecondsPerSecond ~/
      (header.bitrateKbps * 1000);
  return _durationFromMicros(micros);
}

Duration? _parseXing(Uint8List bytes, int offset, _MpegFrameHeader header) {
  if (offset < 0 || offset + 8 > bytes.length) return null;
  final magic = String.fromCharCodes(bytes, offset, offset + 4);
  if (magic != 'Xing' && magic != 'Info') return null;
  final flags = _u32BE(bytes, offset + 4);
  if ((flags & 0x01) == 0) return null; // 没有帧数字段
  final pos = offset + 8;
  if (pos + 4 > bytes.length) return null;
  final frames = _u32BE(bytes, pos);
  if (frames <= 0) return null;
  final samples = frames * header.samplesPerFrame;
  final micros = samples * Duration.microsecondsPerSecond ~/ header.sampleRate;
  return _durationFromMicros(micros);
}

Duration? _parseVbri(Uint8List bytes, int offset, _MpegFrameHeader header) {
  if (offset < 0 || offset + 18 > bytes.length) return null;
  if (!_matches(bytes, offset, const [0x56, 0x42, 0x52, 0x49])) return null;
  // 布局：magic(4) + version(2) + delay(2) + quality(2) + bytes(4) + frames(4)。
  final frames = _u32BE(bytes, offset + 14);
  if (frames <= 0) return null;
  final samples = frames * header.samplesPerFrame;
  final micros = samples * Duration.microsecondsPerSecond ~/ header.sampleRate;
  return _durationFromMicros(micros);
}

// ---------------------------------------------------------------------------
// FLAC
// ---------------------------------------------------------------------------

Duration? _parseFlac(Uint8List bytes, int offset) {
  if (offset < 0 || offset + 42 > bytes.length) return null;
  if (!_matches(bytes, offset, _flacMagic)) return null;
  final blockHeader = offset + 4;
  final type = bytes[blockHeader] & 0x7F;
  final length =
      (bytes[blockHeader + 1] << 16) |
      (bytes[blockHeader + 2] << 8) |
      bytes[blockHeader + 3];
  if (type != 0 || length < 34) return null;
  // STREAMINFO 载荷起点：min/max block(2+2) + min/max frame(3+3) = 10 字节，
  // 随后 8 字节打包 sampleRate(20) / channels(3) / bps(5) / totalSamples(36)。
  final p = blockHeader + 4;
  if (p + 34 > bytes.length) return null;
  final sampleRate =
      (bytes[p + 10] << 12) | (bytes[p + 11] << 4) | (bytes[p + 12] >> 4);
  final totalSamples =
      ((bytes[p + 13] & 0x0F) << 32) |
      (bytes[p + 14] << 24) |
      (bytes[p + 15] << 16) |
      (bytes[p + 16] << 8) |
      bytes[p + 17];
  if (sampleRate <= 0 || totalSamples <= 0) return null;
  final micros = totalSamples * Duration.microsecondsPerSecond ~/ sampleRate;
  return _durationFromMicros(micros);
}

// ---------------------------------------------------------------------------
// WAV
// ---------------------------------------------------------------------------

Duration? _wavDuration({
  required int? byteRate,
  required int? dataSize,
  required int? dataStart,
  required int totalLength,
}) {
  if (byteRate == null || byteRate <= 0) return null;
  if (dataSize == null || dataStart == null) return null;
  var effective = dataSize;
  if (effective <= 0 || effective == 0xFFFFFFFF) {
    if (totalLength <= dataStart) return null;
    effective = totalLength - dataStart;
  }
  final micros = effective * Duration.microsecondsPerSecond ~/ byteRate;
  return _durationFromMicros(micros);
}

Duration? _parseWavBytes(
  Uint8List bytes,
  int offset, {
  required int totalLength,
}) {
  if (offset < 0 || offset + 12 > bytes.length) return null;
  if (!_matches(bytes, offset, _riffMagic) ||
      !_matches(bytes, offset + 8, _waveMagic)) {
    return null;
  }
  var pos = offset + 12;
  int? byteRate;
  int? dataSize;
  int? dataStart;
  var guard = 0;
  while (pos + 8 <= bytes.length && guard++ < _maxChunks) {
    final id = String.fromCharCodes(bytes, pos, pos + 4);
    final size = _u32LE(bytes, pos + 4);
    final payload = pos + 8;
    if (id == 'fmt ') {
      if (payload + 12 <= bytes.length) {
        final rate = _u32LE(bytes, payload + 8);
        if (rate > 0) byteRate = rate;
      }
    } else if (id == 'data') {
      dataSize = size;
      dataStart = payload - offset;
      if (byteRate != null) break;
      // data 在 fmt 之前（少见但合法）：跳过数据块继续找 fmt。
    }
    final padded = size + (size.isOdd ? 1 : 0);
    final next = payload + padded;
    if (next <= pos) break;
    pos = next;
  }
  return _wavDuration(
    byteRate: byteRate,
    dataSize: dataSize,
    dataStart: dataStart,
    totalLength: totalLength,
  );
}

Future<Duration?> _probeWavFile(
  RandomAccessFile raf,
  int fileLength, {
  required int startOffset,
}) async {
  if (startOffset < 0 || startOffset + 12 > fileLength) return null;
  final riff = await _readAt(raf, startOffset, 12);
  if (riff.length < 12 ||
      !_matches(riff, 0, _riffMagic) ||
      !_matches(riff, 8, _waveMagic)) {
    return null;
  }
  var pos = startOffset + 12;
  int? byteRate;
  int? dataSize;
  int? dataStart;
  var guard = 0;
  while (pos + 8 <= fileLength && guard++ < _maxChunks) {
    final header = await _readAt(raf, pos, 8);
    if (header.length < 8) break;
    final id = String.fromCharCodes(header, 0, 4);
    final size = _u32LE(header, 4);
    final payloadStart = pos + 8;
    if (id == 'fmt ') {
      if (size < 12) break;
      final fmt = await _readAt(raf, payloadStart, size < 16 ? size : 16);
      if (fmt.length >= 12) {
        final rate = _u32LE(fmt, 8);
        if (rate > 0) byteRate = rate;
      }
    } else if (id == 'data') {
      dataSize = size;
      dataStart = payloadStart;
    }
    if (byteRate != null && dataSize != null) break;
    final padded = size + (size.isOdd ? 1 : 0);
    final next = payloadStart + padded;
    if (next <= pos) return null;
    pos = next;
  }
  return _wavDuration(
    byteRate: byteRate,
    dataSize: dataSize,
    dataStart: dataStart,
    totalLength: fileLength,
  );
}

// ---------------------------------------------------------------------------
// OGG / Opus / Vorbis
// ---------------------------------------------------------------------------

class _OggFirstPage {
  const _OggFirstPage({
    required this.serial,
    required this.isOpus,
    required this.sampleRate,
  });

  final int serial;
  final bool isOpus;
  final int? sampleRate;
}

_OggFirstPage? _parseOggFirstPage(Uint8List bytes, int offset) {
  if (offset < 0 || offset + 27 > bytes.length) return null;
  if (!_matches(bytes, offset, _oggMagic)) return null;
  if (bytes[offset + 4] != 0) return null; // 只支持 Ogg 版本 0
  final serial = _u32LE(bytes, offset + 14);
  final segments = bytes[offset + 26];
  final segTableStart = offset + 27;
  if (segTableStart + segments > bytes.length) return null;
  final payloadStart = segTableStart + segments;
  final avail = bytes.length - payloadStart;
  if (avail <= 0) return null;

  // Opus：首包 "OpusHead"；granule 固定按 48 kHz 计。
  if (avail >= 8 && _matches(bytes, payloadStart, 'OpusHead'.codeUnits)) {
    return _OggFirstPage(serial: serial, isOpus: true, sampleRate: 48000);
  }
  // Vorbis：首包 0x01 "vorbis"，sampleRate 在包内偏移 12。
  if (avail >= 16 &&
      bytes[payloadStart] == 0x01 &&
      _matches(bytes, payloadStart + 1, 'vorbis'.codeUnits)) {
    final rate = _u32LE(bytes, payloadStart + 12);
    return _OggFirstPage(
      serial: serial,
      isOpus: false,
      sampleRate: rate > 0 ? rate : null,
    );
  }
  // 不认识的 Ogg 编解码器：无法确定时长。
  return null;
}

Duration? _parseOggTail(Uint8List tail, {required _OggFirstPage first}) {
  if (tail.length < 27) return null;
  final rate = first.isOpus ? 48000 : first.sampleRate;
  if (rate == null || rate <= 0) return null;
  // 从尾部向前找最后一个属于同一逻辑流的 Ogg 页。
  for (var i = tail.length - 27; i >= 0; i--) {
    if (!_matches(tail, i, _oggMagic)) continue;
    if (tail[i + 4] != 0) continue;
    final serial = _u32LE(tail, i + 14);
    if (serial != first.serial) continue;
    final granule = _s64LE(tail, i + 6);
    if (granule <= 0) continue;
    final micros = granule * Duration.microsecondsPerSecond ~/ rate;
    final duration = _durationFromMicros(micros);
    if (duration != null) return duration;
  }
  return null;
}

// ---------------------------------------------------------------------------
// M4A / MP4
// ---------------------------------------------------------------------------

Duration? _parseMvhd(Uint8List bytes, int payloadStart, int payloadLen) {
  if (payloadLen < 20 || payloadStart < 0) return null;
  if (payloadStart + 20 > bytes.length) return null;
  final version = bytes[payloadStart];
  final int timescale;
  final int duration;
  if (version == 1) {
    if (payloadLen < 32 || payloadStart + 32 > bytes.length) return null;
    timescale = _u32BE(bytes, payloadStart + 20);
    duration = _u64BE(bytes, payloadStart + 24);
  } else {
    timescale = _u32BE(bytes, payloadStart + 12);
    duration = _u32BE(bytes, payloadStart + 16);
  }
  if (timescale <= 0 || duration <= 0) return null;
  if (version == 1 && duration == -1) return null;
  if (version == 0 && duration == 0xFFFFFFFF) return null;
  final micros = duration * 1000000 / timescale;
  if (micros <= 0 || !micros.isFinite) return null;
  final rounded = micros.round();
  if (rounded <= 0) return null;
  return Duration(microseconds: rounded);
}

/// 在内存中的 moov 载荷里找 mvhd。
Duration? _parseMoov(Uint8List moov) {
  var pos = 0;
  var guard = 0;
  while (pos + 8 <= moov.length && guard++ < _maxMp4Boxes) {
    final size32 = _u32BE(moov, pos);
    final type = String.fromCharCodes(moov, pos + 4, pos + 8);
    var headerSize = 8;
    final int boxSize;
    if (size32 == 1) {
      if (pos + 16 > moov.length) return null;
      boxSize = _u64BE(moov, pos + 8);
      headerSize = 16;
    } else if (size32 == 0) {
      boxSize = moov.length - pos;
    } else {
      boxSize = size32;
    }
    if (boxSize < headerSize) return null;
    final end = pos + boxSize;
    if (end > moov.length) break;
    if (type == 'mvhd') {
      return _parseMvhd(moov, pos + headerSize, boxSize - headerSize);
    }
    pos = end;
  }
  return null;
}

Duration? _parseMp4Bytes(Uint8List bytes, int startOffset) {
  var offset = startOffset;
  var guard = 0;
  while (offset + 8 <= bytes.length && guard++ < _maxMp4Boxes) {
    final size32 = _u32BE(bytes, offset);
    final type = String.fromCharCodes(bytes, offset + 4, offset + 8);
    var headerSize = 8;
    final int boxSize;
    if (size32 == 1) {
      if (offset + 16 > bytes.length) return null;
      boxSize = _u64BE(bytes, offset + 8);
      headerSize = 16;
    } else if (size32 == 0) {
      boxSize = bytes.length - offset;
    } else {
      boxSize = size32;
    }
    if (boxSize < headerSize) return null;
    if (type == 'moov') {
      final payloadEnd = offset + boxSize <= bytes.length
          ? offset + boxSize
          : bytes.length;
      final payload = _slice(bytes, offset + headerSize, payloadEnd);
      return _parseMoov(payload);
    }
    final next = offset + boxSize;
    if (next <= offset || next > bytes.length) return null;
    offset = next;
  }
  return null;
}

Future<Duration?> _probeMoovFile(
  RandomAccessFile raf,
  int payloadStart,
  int payloadSize,
) async {
  if (payloadStart < 0 || payloadSize < 8) return null;
  final end = payloadStart + payloadSize;
  var pos = payloadStart;
  var guard = 0;
  while (pos + 8 <= end && guard++ < _maxMp4Boxes) {
    final header = await _readAt(raf, pos, 16);
    if (header.length < 8) return null;
    final size32 = _u32BE(header, 0);
    final type = String.fromCharCodes(header, 4, 8);
    var headerSize = 8;
    final int boxSize;
    if (size32 == 1) {
      if (header.length < 16) return null;
      boxSize = _u64BE(header, 8);
      headerSize = 16;
    } else if (size32 == 0) {
      boxSize = end - pos;
    } else {
      boxSize = size32;
    }
    if (boxSize < headerSize) return null;
    final boxEnd = pos + boxSize;
    if (boxEnd > end) break;
    if (type == 'mvhd') {
      final payloadLen = boxSize - headerSize;
      final payload = await _readAt(raf, pos + headerSize, payloadLen);
      return _parseMvhd(payload, 0, payload.length);
    }
    pos = boxEnd;
  }
  return null;
}

Future<Duration?> _probeMp4File(
  RandomAccessFile raf,
  int fileLength, {
  required int startOffset,
}) async {
  var offset = startOffset;
  var guard = 0;
  while (offset + 8 <= fileLength && guard++ < _maxMp4Boxes) {
    final header = await _readAt(raf, offset, 16);
    if (header.length < 8) return null;
    final size32 = _u32BE(header, 0);
    final type = String.fromCharCodes(header, 4, 8);
    var headerSize = 8;
    final int boxSize;
    if (size32 == 1) {
      if (header.length < 16) return null;
      boxSize = _u64BE(header, 8);
      headerSize = 16;
    } else if (size32 == 0) {
      boxSize = fileLength - offset;
    } else {
      boxSize = size32;
    }
    if (boxSize < headerSize) return null;
    final payloadStart = offset + headerSize;
    if (type == 'moov') {
      final declaredEnd = offset + boxSize;
      final payloadSize = declaredEnd > fileLength
          ? fileLength - payloadStart
          : boxSize - headerSize;
      if (payloadSize <= 0) return null;
      return _probeMoovFile(raf, payloadStart, payloadSize);
    }
    final next = offset + boxSize;
    if (next <= offset) return null;
    offset = next;
  }
  return null;
}
