import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

/// 极简 WebDAV 客户端：只覆盖备份需要的几个动作。
///
/// 不引入第三方包的原因：pub.dev 上的 WebDAV 包都强依赖 dio，且不暴露
/// 证书回调（自建 WebDAV 常自签证书，需要放宽校验）。这里直接用 dart:io
/// 的 HttpClient，体积小、可控，并与 [MediaProxyServer] 的证书策略一致。
///
/// 认证只支持 Basic Auth（绝大多数 WebDAV 服务器都支持）。
///
/// **针对坚果云等有访问限制的服务做了加固：**
/// - 全局请求限流：30 分钟内不超过 [maxRequestsPerWindow] 次（默认 580，
///   坚果云上限 600，留安全余量），并保证相邻请求最小间隔；
/// - 429/5xx 自动指数退避重试，尊重服务端 `Retry-After`；
/// - 目录创建结果缓存，避免每次都重复发 MKCOL。
class WebDavClient {
  WebDavClient({
    required this.baseUrl,
    required this.username,
    required this.password,
    this.allowInvalidCertificate = false,
    this.maxAttempts = 3,
  });

  /// 服务器根地址（可含子路径），如 `https://dav.jianguoyun.com/dav/`。
  final String baseUrl;
  final String username;
  final String password;

  /// 是否放宽证书校验（自签证书场景）。
  final bool allowInvalidCertificate;

  /// 单个请求最多尝试次数（含首次）。仅对可重试错误生效。
  final int maxAttempts;

  static const _connectTimeout = Duration(seconds: 15);
  static const _ioTimeout = Duration(seconds: 60);
  static const _maxBackoff = Duration(seconds: 30);

  static final _rand = Random();

  /// 已确认存在的远端目录（key 为完整 URI），避免重复 MKCOL。
  /// 实例字段：不再跨实例共享，换服务器/换配置各用各的。
  final Set<String> _knownDirs = {};

  /// [baseUrl] 自身路径是否已尝试建过（每次实例只做一次）。
  bool _baseDirsEnsured = false;

  String get _authHeader {
    final raw = '$username:$password';
    return 'Basic ${base64Encode(utf8.encode(raw))}';
  }

  HttpClient _newClient() {
    final client = HttpClient()..connectionTimeout = _connectTimeout;
    if (allowInvalidCertificate) {
      client.badCertificateCallback = (cert, host, port) => true;
    }
    return client;
  }

  /// 规范化后的根 URL（去掉结尾多余斜杠，统一用 `/` 拼接）。
  String get normalizedBase {
    var b = baseUrl.trim();
    while (b.endsWith('/')) {
      b = b.substring(0, b.length - 1);
    }
    return b;
  }

  Uri _uriFor(String path) {
    final clean = path.startsWith('/') ? path.substring(1) : path;
    final joined = clean.isEmpty ? normalizedBase : '$normalizedBase/$clean';
    return Uri.parse(joined);
  }

  // ---- 请求核心（含限流 + 退避重试）----

  Future<({int status, List<int> body})> _send(
    String method,
    String path, {
    List<int>? body,
    Map<String, String>? headers,
    bool expectAnyStatus = false,
    Uri? absoluteUri,
  }) async {
    var attempt = 0;
    while (true) {
      attempt++;
      // 限流：全局窗口计数 + 最小间隔（超限直接抛 WebDavException）。
      await _RequestLimiter.instance.acquire();

      ({int status, List<int> body, Duration? retryAfter}) res;
      try {
        res = await _sendOnce(
          method,
          path,
          body: body,
          headers: headers,
          absoluteUri: absoluteUri,
        );
      } on SocketException catch (e) {
        if (attempt < maxAttempts) {
          await _backoff(attempt, null);
          continue;
        }
        throw WebDavException('网络连接失败：${e.message}');
      } on TimeoutException {
        if (attempt < maxAttempts) {
          await _backoff(attempt, null);
          continue;
        }
        throw WebDavException('请求超时，请检查网络或服务器地址');
      }

      final status = res.status;
      // 可重试的瞬态错误：退避后重试。
      if (_isRetryable(status) && attempt < maxAttempts) {
        await _backoff(attempt, res.retryAfter);
        continue;
      }
      if (!expectAnyStatus && (status < 200 || status >= 300)) {
        throw _mapError(status);
      }
      return (status: status, body: res.body);
    }
  }

  Future<({int status, List<int> body, Duration? retryAfter})> _sendOnce(
    String method,
    String path, {
    List<int>? body,
    Map<String, String>? headers,
    Uri? absoluteUri,
  }) async {
    final client = _newClient();
    try {
      final req = await client
          .openUrl(method, absoluteUri ?? _uriFor(path))
          .timeout(_connectTimeout);
      req.headers.set(HttpHeaders.authorizationHeader, _authHeader);
      // 坚果云要求 User-Agent 非空；这里固定标识应用，便于服务端统计。
      req.headers.set(HttpHeaders.userAgentHeader, 'pomelo-backup/1.0');
      headers?.forEach(req.headers.set);
      if (body != null) {
        req.headers.contentLength = body.length;
        req.add(body);
      }
      final resp = await req.close().timeout(_ioTimeout);
      final bytes = await resp
          .fold<List<int>>(<int>[], (acc, chunk) => acc..addAll(chunk))
          .timeout(_ioTimeout);
      return (
        status: resp.statusCode,
        body: bytes,
        retryAfter: _parseRetryAfter(resp.headers),
      );
    } finally {
      client.close();
    }
  }

  bool _isRetryable(int status) =>
      status == 429 ||
      status == 500 ||
      status == 502 ||
      status == 503 ||
      status == 504;

  Duration? _parseRetryAfter(HttpHeaders headers) {
    final raw = headers.value(HttpHeaders.retryAfterHeader);
    if (raw == null || raw.trim().isEmpty) return null;
    final trimmed = raw.trim();
    final secs = int.tryParse(trimmed);
    if (secs != null) {
      final d = Duration(seconds: secs);
      return d > _maxBackoff ? _maxBackoff : d;
    }
    try {
      final when = HttpDate.parse(trimmed);
      final d = when.difference(DateTime.now());
      if (d.isNegative) return Duration.zero;
      return d > _maxBackoff ? _maxBackoff : d;
    } catch (_) {
      return null;
    }
  }

  Future<void> _backoff(int attempt, Duration? retryAfter) async {
    final base =
        retryAfter ?? Duration(milliseconds: 500 * (1 << (attempt - 1)));
    // 加 ±20% 抖动，避免多客户端同步重试。
    final jitterMs = (base.inMilliseconds * 0.2 * (_rand.nextDouble() * 2 - 1))
        .round();
    var ms = base.inMilliseconds + jitterMs;
    if (ms < 0) ms = 0;
    if (ms > _maxBackoff.inMilliseconds) ms = _maxBackoff.inMilliseconds;
    await Future<void>.delayed(Duration(milliseconds: ms));
  }

  // ---- 公开动作 ----

  /// 探测地址与凭据是否可用（PROPFIND Depth:0 根路径）。
  Future<void> ping() async {
    await _send(
      'PROPFIND',
      '',
      headers: {'Depth': '0'},
      body: utf8.encode(
        '<?xml version="1.0"?><d:propfind xmlns:d="DAV:"><d:prop><d:resourcetype/></d:prop></d:propfind>',
      ),
    );
  }

  /// 确保远端目录存在，不存在则逐级创建。
  ///
  /// WebDAV 的 MKCOL 只能一次建一层，父目录不存在会 409。这里分两段：
  ///
  /// 1. 先按 [baseUrl] 自身的路径逐段创建——用户很可能是手填
  ///    `https://dav.jianguoyun.com/dav/bak`，而 `bak` 这一层压根没建过，
  ///    此时直接 MKCOL `bak/pomelo` 必然 409（这就是「立即备份报父目录不存在」
  ///    的根因）。
  /// 2. 再建 [relativeDir] 的每一层。
  ///
  /// 已成功建过的目录记入 [_knownDirs]，后续调用不再重复请求。
  Future<void> ensureDirectory(String relativeDir) async {
    await _ensureBaseDirs();
    final segs = relativeDir
        .split('/')
        .where((s) => s.trim().isNotEmpty)
        .toList();
    if (segs.isEmpty) return;
    var built = '';
    for (final seg in segs) {
      built = built.isEmpty ? seg : '$built/$seg';
      final key = _uriFor(built).toString();
      if (_knownDirs.contains(key)) continue;
      final res = await _send('MKCOL', built, expectAnyStatus: true);
      // 2xx = 新建成功；405 = 已存在。两者都视为目录可用。
      if ((res.status >= 200 && res.status < 300) || res.status == 405) {
        _knownDirs.add(key);
      } else {
        throw _mapError(res.status);
      }
    }
  }

  /// 逐段创建 [baseUrl] 路径上的目录。
  ///
  /// 注意这里的路径是**相对域名根**的（如 `/dav/bak`），不能用 [_uriFor]
  /// 拼接——那个是相对 baseUrl 的，会拼出 `/dav/bak/dav/bak`。
  /// **跳过首段**：那是服务器上的顶层集合（如坚果云的 `/dav`），由服务端
  /// 预置、通常也不允许客户端创建，对它 MKCOL 没有参考价值。
  Future<void> _ensureBaseDirs() async {
    if (_baseDirsEnsured) return;
    _baseDirsEnsured = true;
    final base = Uri.parse(normalizedBase);
    final segs = base.pathSegments.where((s) => s.trim().isNotEmpty).toList();
    if (segs.length <= 1) return; // 只有顶层集合，无需创建
    var built = segs.first;
    for (final seg in segs.skip(1)) {
      built = '$built/$seg';
      // 相对域名根解析：base.replace(path: '/$built')。
      final target = base.replace(path: '/$built');
      final res = await _send(
        'MKCOL',
        '',
        expectAnyStatus: true,
        absoluteUri: target,
      );
      if ((res.status >= 200 && res.status < 300) || res.status == 405) {
        _knownDirs.add(target.toString());
      } else {
        // 用户填的目标目录建不出来，说明配置有问题，直接报错。
        throw _mapError(res.status);
      }
    }
  }

  /// 上传字节到远端路径（PUT 覆盖）。
  ///
  /// 409 通常意味着「父目录不存在」——可能是远端目录被服务器清理、而本地
  /// `_knownDirs` 还缓存着「已存在」。此时清掉目录缓存重试一次。
  Future<void> upload(String relativePath, List<int> bytes) async {
    try {
      await _send(
        'PUT',
        relativePath,
        body: bytes,
        headers: {HttpHeaders.contentTypeHeader: 'application/json'},
      );
    } on WebDavException catch (e) {
      if (e.statusCode == 409) {
        _knownDirs.clear();
        final dir = relativePath.contains('/')
            ? relativePath.substring(0, relativePath.lastIndexOf('/'))
            : '';
        if (dir.isNotEmpty) await ensureDirectory(dir);
        await _send(
          'PUT',
          relativePath,
          body: bytes,
          headers: {HttpHeaders.contentTypeHeader: 'application/json'},
        );
      } else {
        rethrow;
      }
    }
  }

  /// 下载远端文件字节。
  Future<List<int>> download(String relativePath) async {
    final res = await _send('GET', relativePath);
    return res.body;
  }

  /// 移动/重命名远端文件（WebDAV MOVE），目标存在时覆盖。
  ///
  /// 用于「先 PUT 到临时名、再 MOVE 到正式名」的原子替换：避免直接 PUT 覆盖
  /// 时中途断网把唯一的备份文件截断。
  ///
  /// **`Overwrite: T` 不是所有服务器都认。** 坚果云等实现在目标已存在时
  /// 直接返回 409，无视 Overwrite 头——这正是「第一次备份成功、之后每次
  /// 都报父目录不存在 409、且远端残留一个 .tmp」的根因：MKCOL 早就成功了，
  /// 报错的是这里的 MOVE。遇到 409 就先删目标再重试一次。
  ///
  /// [overwrite] 为 false 时语义是「目标存在就失败」，此时不删目标，直接
  /// 把 409 抛给调用方。
  ///
  /// 部分服务器不实现 MOVE（405/501），此时抛给调用方决定回退策略。
  Future<void> move(String from, String to, {bool overwrite = true}) async {
    try {
      await _send(
        'MOVE',
        from,
        headers: {
          'Destination': _uriFor(to).toString(),
          'Overwrite': overwrite ? 'T' : 'F',
        },
      );
    } on WebDavException catch (e) {
      if (e.statusCode != 409 || !overwrite) rethrow;
      // 目标已存在：先删掉再 MOVE。删完仍失败就把原始错误抛出去，
      // 不要用删除的失败盖住 MOVE 的失败。
      await _deleteQuietly(to);
      await _send(
        'MOVE',
        from,
        headers: {'Destination': _uriFor(to).toString(), 'Overwrite': 'T'},
      );
    }
  }

  /// 删除远端文件，目标不存在等失败一律忽略。
  ///
  /// 用在「覆盖式 MOVE 前先清目标」这类**尽力而为**的场景。
  Future<void> _deleteQuietly(String relativePath) async {
    try {
      await _send('DELETE', relativePath, expectAnyStatus: true);
    } catch (_) {
      // 网络抖动等：交给后续 MOVE 自己报错，这里不掩盖。
    }
  }

  /// 删除远端文件（公开版，语义同 [_deleteQuietly]）。
  ///
  /// 供「清理旧版备份文件」这类调用方使用：删不掉不该让整个流程失败。
  Future<void> delete(String relativePath) => _deleteQuietly(relativePath);

  /// 远端文件是否存在。
  Future<bool> exists(String relativePath) async {
    final res = await _send(
      'PROPFIND',
      relativePath,
      headers: {'Depth': '0'},
      expectAnyStatus: true,
    );
    return res.status >= 200 && res.status < 300;
  }

  WebDavException _mapError(int status) {
    // 409 的含义取决于方法：MKCOL/PUT 是父目录不存在，MOVE 是目标冲突。
    // 统一说成「父目录不存在」会把用户和排查者一起带偏——本项目就曾因为
    // 这句文案，把 MOVE 冲突误判成建目录问题，连查两轮。
    final message = switch (status) {
      401 => '账号或密码错误（401）',
      403 => '没有访问权限（403）',
      404 => '远端路径不存在（404）',
      405 => '操作不被允许（405）',
      409 => '远端冲突（409）：目录缺失或目标文件被占用',
      429 => '请求过于频繁（429），请稍后再试（坚果云限制：30 分钟 600 次）',
      503 => '服务器暂时不可用（503），请稍后再试',
      507 => '服务器存储空间不足（507）',
      _ => 'WebDAV 请求失败（HTTP $status）',
    };
    return WebDavException(message, statusCode: status);
  }

  // ---- 测试辅助 ----

  /// 仅供测试：重置全局限流与目录缓存，避免用例间相互影响。
  static void resetThrottleForTest({Duration? minInterval, int? maxPerWindow}) {
    _RequestLimiter.instance.reset(
      minInterval: minInterval,
      maxPerWindow: maxPerWindow,
    );
  }
}

/// 全局请求限流器：所有 [WebDavClient] 实例共享。
///
/// 坚果云免费版限制「30 分钟内最多 600 次请求」，超限会返回 429 甚至临时封禁。
/// 这里用滚动窗口计数 + 最小间隔双保险，宁可慢一点也不触发封禁。
class _RequestLimiter {
  _RequestLimiter._();

  static final _RequestLimiter instance = _RequestLimiter._();

  static const Duration _window = Duration(minutes: 30);
  static const int _defaultMaxPerWindow = 580; // 坚果云 600，留余量
  static const Duration _defaultMinInterval = Duration(milliseconds: 350);

  int _maxPerWindow = _defaultMaxPerWindow;
  Duration _minInterval = _defaultMinInterval;

  final List<DateTime> _stamps = [];
  DateTime? _lastRequest;
  Future<void> _chain = Future<void>.value();

  /// 串行化获取一个请求配额；超窗口上限时抛 [WebDavException]。
  Future<void> acquire() {
    final next = _chain.then((_) => _acquireNow());
    // 链本身吞掉异常，避免一次失败阻断后续请求；错误仍传给调用者。
    _chain = next.catchError((Object _) {});
    return next;
  }

  Future<void> _acquireNow() async {
    final now = DateTime.now();
    final cutoff = now.subtract(_window);
    _stamps.removeWhere((t) => t.isBefore(cutoff));

    if (_stamps.length >= _maxPerWindow) {
      throw WebDavException(
        '请求过于频繁：30 分钟内已达 $_maxPerWindow 次上限，请稍后再试'
        '（坚果云限制：30 分钟 600 次）',
        statusCode: 429,
      );
    }

    if (_lastRequest != null) {
      final elapsed = now.difference(_lastRequest!);
      final wait = _minInterval - elapsed;
      if (wait > Duration.zero) {
        await Future<void>.delayed(wait);
      }
    }

    final stamp = DateTime.now();
    _lastRequest = stamp;
    _stamps.add(stamp);
  }

  void reset({Duration? minInterval, int? maxPerWindow}) {
    _stamps.clear();
    _lastRequest = null;
    _chain = Future<void>.value();
    _minInterval = minInterval ?? _defaultMinInterval;
    _maxPerWindow = maxPerWindow ?? _defaultMaxPerWindow;
  }
}

/// WebDAV 操作失败，[message] 可直接展示给用户。
class WebDavException implements Exception {
  WebDavException(this.message, {this.statusCode});

  final String message;
  final int? statusCode;

  @override
  String toString() => message;
}
