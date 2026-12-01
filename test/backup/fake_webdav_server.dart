import 'dart:convert';
import 'dart:io';

/// 极简内存 WebDAV 服务器，实现 PROPFIND / MKCOL / PUT / GET / MOVE / DELETE。
///
/// 语义刻意按「服务端实现差异」这一真实痛点来写，而不是按理想规范：
///
/// - MKCOL 严格按 RFC 4918：父目录不存在返回 409，已存在返回 405；
/// - **MOVE 默认模拟坚果云**：目标已存在时无视 `Overwrite: T` 直接 409。
///   这正是「备份成功一次后再备份就报 409」的根因所在——真实服务器上
///   `Overwrite` 头不保证被遵守，客户端必须自己兜底。
///
/// 之前这个 fake 只在单个测试文件里、且 MKCOL 对 `pomelo` 开了后门，
/// 把真实缺陷掩盖了两次。抽出来共享，就是为了让语义只有一处定义。
class FakeWebDavServer {
  FakeWebDavServer(this._root, {this.honorOverwriteOnMove = false});

  /// 挂载根路径，如 `/dav`。
  final String _root;

  /// MOVE 是否遵守 `Overwrite: T`。
  ///
  /// 默认 `false`（模拟坚果云：目标存在就 409）。设为 `true` 可测另一类
  /// 服务器：直接覆盖成功，不需要客户端兜底。
  final bool honorOverwriteOnMove;

  late HttpServer _server;

  final Map<String, List<int>> files = {};
  final Set<String> dirs = {};
  final List<String> authSeen = [];

  /// 按顺序记录收到的方法 + 相对路径，用于断言「有没有发多余请求」。
  final List<String> calls = [];

  bool requireAuth = true;

  /// 前 N 次 GET 返回 429（用于验证退避重试）。
  int rateLimitGetTimes = 0;
  int getCount = 0;

  int get port => _server.port;
  String get baseUrl => 'http://127.0.0.1:$port$_root';

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen(_handle);
  }

  Future<void> _handle(HttpRequest req) async {
    final auth = req.headers.value(HttpHeaders.authorizationHeader);
    if (auth != null) authSeen.add(auth);
    if (requireAuth && auth != 'Basic ${base64Encode(utf8.encode('u:p'))}') {
      req.response.statusCode = 401;
      await req.response.close();
      return;
    }
    // 去掉挂载根，得到相对路径。
    var path = req.uri.path;
    if (path.startsWith(_root)) path = path.substring(_root.length);
    path = path.replaceAll(RegExp(r'^/+|/+$'), '');
    calls.add('${req.method} $path');

    switch (req.method) {
      case 'PROPFIND':
        // 根或已存在项返回 207；否则 404。
        final exists =
            path.isEmpty || files.containsKey(path) || dirs.contains(path);
        req.response.statusCode = exists ? 207 : 404;

      case 'MKCOL':
        // 已存在返回 405，父目录不存在返回 409。
        if (dirs.contains(path)) {
          req.response.statusCode = 405;
        } else {
          final parent = _parentOf(path);
          // 严格按 WebDAV 语义：父目录必须在 dirs 里真实存在过。
          // 不设任何特判——之前这里对 'pomelo' 开了后门，正好掩盖了
          // 「baseUrl 子目录不存在时 MKCOL 必 409」这个真实缺陷。
          if (parent.isNotEmpty && !dirs.contains(parent)) {
            req.response.statusCode = 409;
          } else {
            dirs.add(path);
            req.response.statusCode = 201;
          }
        }

      case 'PUT':
        final body = await req.fold<List<int>>(<int>[], (a, c) => a..addAll(c));
        final parent = _parentOf(path);
        if (parent.isNotEmpty && !dirs.contains(parent)) {
          req.response.statusCode = 409; // 父目录不存在
        } else {
          files[path] = body;
          req.response.statusCode = 201;
        }

      case 'GET':
        getCount++;
        if (getCount <= rateLimitGetTimes) {
          req.response.statusCode = 429;
          req.response.headers.set(HttpHeaders.retryAfterHeader, '0');
        } else {
          final f = files[path];
          if (f == null) {
            req.response.statusCode = 404;
          } else {
            req.response.statusCode = 200;
            req.response.add(f);
          }
        }

      case 'MOVE':
        final destRaw = req.headers.value('Destination');
        if (destRaw == null) {
          req.response.statusCode = 400;
          break;
        }
        var dest = Uri.parse(destRaw).path;
        if (dest.startsWith(_root)) dest = dest.substring(_root.length);
        dest = dest.replaceAll(RegExp(r'^/+|/+$'), '');
        final src = files[path];
        if (src == null) {
          req.response.statusCode = 404;
          break;
        }
        final overwrite = req.headers.value('Overwrite') ?? 'T';
        final destExists = files.containsKey(dest) || dirs.contains(dest);
        if (destExists && (overwrite == 'F' || !honorOverwriteOnMove)) {
          // 坚果云行为：无视 Overwrite: T，目标存在直接 409。
          req.response.statusCode = 409;
          break;
        }
        files.remove(path);
        files[dest] = src;
        req.response.statusCode = 201;

      case 'DELETE':
        if (files.remove(path) != null) {
          req.response.statusCode = 204;
        } else if (dirs.remove(path)) {
          req.response.statusCode = 204;
        } else {
          req.response.statusCode = 404;
        }

      default:
        req.response.statusCode = 405;
    }
    await req.response.close();
  }

  static String _parentOf(String path) =>
      path.contains('/') ? path.substring(0, path.lastIndexOf('/')) : '';

  Future<void> stop() => _server.close(force: true);
}
