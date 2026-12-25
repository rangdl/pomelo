import 'dart:convert';

/// Pomelo 插件格式 v1 的 JS 侧兼容层。
///
/// 负责三件事：
/// 1. 注入不可写的全局 `pm` 命名空间，`pm.definePlugin` 只做登记；
/// 2. 提供 `ctx` 工厂（settings / host / http / cache / storage / log / error）；
/// 3. 把宿主注入的设置与宿主信息写进运行时状态。
///
/// 所有请求都复用 quickjs_engine 已启用的 XMLHttpRequest，不新增原生桥。
class PmCompat {
  const PmCompat._();

  /// 19 个可用方法名，顺序与规范一致。
  static const List<String> methods = [
    'search',
    'getMediaSource',
    'getLyric',
    'getMusicInfo',
    'getMusicComments',
    'getTopLists',
    'getTopListDetail',
    'getRecommendSheetTags',
    'getRecommendSheetsByTag',
    'getMusicSheetInfo',
    'getArtistWorks',
    'getAlbumInfo',
    'importMusicSheet',
    'importMusicItem',
    'getLibraryRoots',
    'getLibraryTracks',
    'getLibraryAlbumArtwork',
    'getLibraryPlaylists',
    'getLibraryPlaylist',
  ];

  /// 可选的登录方法名（反射时与标准方法一起探测）。
  static const List<String> loginMethods = [
    'loginStart',
    'loginAction',
    'loginPoll',
    'loginLogout',
    'loginRefresh',
  ];

  /// 标准方法之外的可选扩展方法（反射时一并探测）。
  static const List<String> optionalMethods = ['getRecommend', 'reportPlay'];

  /// 构造 prelude。必须在插件源码执行前调用一次。
  static String prelude({
    required String pluginId,
    required Map<String, dynamic> settings,
    Map<String, dynamic>? auth,
    required String hostVersion,
    required String platform,
  }) {
    final state = jsonEncode({
      'pluginId': pluginId,
      'settings': settings,
      'auth': auth,
      'host': {'version': hostVersion, 'platform': platform},
      'defs': <dynamic>[],
      'sourceKey': null,
    });
    return '''
(function () {
  var state = $state;
  globalThis.__pm_state = state;

  // 宿主刷新凭证后回灌，保证同一运行时里的 ctx.auth 立即更新。
  globalThis.__pmSetAuth = function (json) {
    try {
      state.auth = json ? JSON.parse(json) : null;
    } catch (e) {
      state.auth = null;
    }
  };

  function has(o, k) { return Object.prototype.hasOwnProperty.call(o, k); }

  // 权限声明缺失时只警告，不阻断调用：先观察一段时间，后续版本再改为禁止。
  // 同一权限只警告一次，避免每次方法调用都刷日志。
  var warnedPermissions = globalThis.__pm_warnedPerms = globalThis.__pm_warnedPerms || {};
  function checkPermission(name, api) {
    var defs = state.defs || [];
    for (var i = 0; i < defs.length; i++) {
      var declared = defs[i] && defs[i].permissions;
      if (Array.isArray(declared) && declared.indexOf(name) >= 0) return;
    }
    if (warnedPermissions[name]) return;
    warnedPermissions[name] = true;
    try {
      push('log', { tag: 'plugin', level: 'warn', message: JSON.stringify(['warn',
        '插件未声明 ' + name + ' 权限，但调用了 ' + api + '（后续版本将禁止）']) });
    } catch (e) {}
  }

  function pmError(code, message, opts) {
    var e = new Error(message == null ? '' : String(message));
    e.code = code == null ? 'UPSTREAM_ERROR' : String(code);
    e.retryable = !!(opts && opts.retryable);
    return e;
  }

  function buildQuery(params) {
    if (!params) return '';
    var parts = [];
    for (var k in params) {
      if (!has(params, k)) continue;
      var v = params[k];
      if (v === undefined || v === null) continue;
      parts.push(encodeURIComponent(k) + '=' + encodeURIComponent(String(v)));
    }
    return parts.length ? ('?' + parts.join('&')) : '';
  }

  // 把 XHR 的 "Name: value" 逐行解析成小写键的对象；同名头用逗号合并。
  function parseResponseHeaders(raw) {
    var out = {};
    if (!raw) return out;
    var lines = String(raw).split('\\n');
    for (var i = 0; i < lines.length; i += 1) {
      var line = lines[i];
      var idx = line.indexOf(':');
      if (idx <= 0) continue;
      var name = line.slice(0, idx).trim().toLowerCase();
      var value = line.slice(idx + 1).trim();
      if (!name) continue;
      if (name === 'set-cookie') {
        // Set-Cookie 的值含逗号（Expires），不能合并，按原始值收集成数组。
        if (!out[name]) out[name] = [];
        out[name].push(value);
        continue;
      }
      out[name] = out[name] ? (out[name] + ', ' + value) : value;
    }
    return out;
  }

  // 把对象编码成 x-www-form-urlencoded；数组值会展开成同名多参数。
  function encodeFields(fields) {
    var parts = [];
    for (var k in fields) {
      if (!has(fields, k) || fields[k] === undefined || fields[k] === null) continue;
      var v = fields[k];
      var list = Object.prototype.toString.call(v) === '[object Array]' ? v : [v];
      for (var i = 0; i < list.length; i += 1) {
        parts.push(encodeURIComponent(k) + '=' + encodeURIComponent(String(list[i])));
      }
    }
    return parts.join('&');
  }

  function httpText(method, url, opts) {
    opts = opts || {};
    return new Promise(function (resolve, reject) {
      var full = String(url) + buildQuery(opts.params);
      var xhr = new XMLHttpRequest();
      try {
        xhr.open(method, full);
      } catch (e) {
        reject(pmError('UPSTREAM_ERROR', '请求地址无效: ' + full));
        return;
      }
      xhr.timeout = opts.timeout || 20000;
      xhr._redirect = opts.redirect === 'manual' ? 'manual' : 'follow';
      var headers = opts.headers || {};
      if (!headers['User-Agent'] && !headers['user-agent']) {
        try {
          xhr.setRequestHeader('User-Agent', 'Pomelo/' + ((state.host && state.host.version) || '0'));
        } catch (e) {}
      }
      for (var h in headers) {
        if (has(headers, h) && headers[h] != null) {
          try { xhr.setRequestHeader(h, '' + headers[h]); } catch (e) {}
        }
      }
      var body = opts.body;
      if (body !== undefined && body !== null && typeof body !== 'string') {
        if (opts.form) {
          body = encodeFields(body);
          if (!headers['Content-Type'] && !headers['content-type']) {
            try { xhr.setRequestHeader('Content-Type', 'application/x-www-form-urlencoded'); } catch (e) {}
          }
        } else {
          body = JSON.stringify(body);
          if (!headers['Content-Type'] && !headers['content-type']) {
            try { xhr.setRequestHeader('Content-Type', 'application/json'); } catch (e) {}
          }
        }
      }
      xhr.onload = function () {
        var status = xhr.status || 0;
        var text = xhr.responseText == null ? '' : String(xhr.responseText);
        // 上限按字节而不是字符：中文一个字符占 3 字节，只看 length 会放过 15MB。
        var textBytes = text.length;
        try { textBytes = new TextEncoder().encode(text).length; } catch (e) {}
        if (textBytes > 5 * 1024 * 1024) {
          reject(pmError('UPSTREAM_ERROR', '响应超过 5MB 上限: ' + full));
          return;
        }
        if (opts.withHeaders) {
          resolve({
            status: status,
            headers: parseResponseHeaders(
              typeof xhr.getAllResponseHeaders === 'function' ? xhr.getAllResponseHeaders() : ''
            ),
            text: text
          });
          return;
        }
        resolve(text);
      };
      xhr.onerror = function () { reject(pmError('UPSTREAM_ERROR', '网络请求失败: ' + full, { retryable: true })); };
      xhr.ontimeout = function () { reject(pmError('UPSTREAM_ERROR', '请求超时: ' + full, { retryable: true })); };
      try {
        xhr.send(body === undefined ? null : body);
      } catch (e) {
        reject(pmError('UPSTREAM_ERROR', '请求发送失败: ' + e));
      }
    });
  }

  function httpBinary(method, url, opts) {
    opts = opts || {};
    return new Promise(function (resolve, reject) {
      var full = String(url) + buildQuery(opts.params);
      var xhr = new XMLHttpRequest();
      try {
        xhr.open(method, full);
      } catch (e) {
        reject(pmError('UPSTREAM_ERROR', '请求地址无效: ' + full));
        return;
      }
      xhr.responseType = 'arraybuffer';
      xhr.timeout = opts.timeout || 20000;
      xhr._redirect = opts.redirect === 'manual' ? 'manual' : 'follow';
      var headers = opts.headers || {};
      if (!headers['User-Agent'] && !headers['user-agent']) {
        try {
          xhr.setRequestHeader('User-Agent', 'Pomelo/' + ((state.host && state.host.version) || '0'));
        } catch (e) {}
      }
      for (var h in headers) {
        if (has(headers, h) && headers[h] != null) {
          try { xhr.setRequestHeader(h, '' + headers[h]); } catch (e) {}
        }
      }
      var body = opts.body;
      if (body !== undefined && body !== null && typeof body !== 'string') {
        if (opts.form) {
          body = encodeFields(body);
          if (!headers['Content-Type'] && !headers['content-type']) {
            try { xhr.setRequestHeader('Content-Type', 'application/x-www-form-urlencoded'); } catch (e) {}
          }
        } else {
          body = JSON.stringify(body);
          if (!headers['Content-Type'] && !headers['content-type']) {
            try { xhr.setRequestHeader('Content-Type', 'application/json'); } catch (e) {}
          }
        }
      }
      xhr.onload = function () {
        var status = xhr.status || 0;
        var buf = xhr.response;
        // 二进制同样限 5MB：在 base64 编码之前拒绝，避免先膨胀再丢弃。
        if (buf && buf.byteLength > 5 * 1024 * 1024) {
          reject(pmError('UPSTREAM_ERROR', '响应超过 5MB 上限: ' + full));
          return;
        }
        var b64 = pmBytesToB64(buf ? new Uint8Array(buf) : new Uint8Array(0));
        if (opts.withHeaders) {
          resolve({
            status: status,
            headers: parseResponseHeaders(
              typeof xhr.getAllResponseHeaders === 'function' ? xhr.getAllResponseHeaders() : ''
            ),
            bytes: b64
          });
          return;
        }
        resolve(b64);
      };
      xhr.onerror = function () { reject(pmError('UPSTREAM_ERROR', '网络请求失败: ' + full, { retryable: true })); };
      xhr.ontimeout = function () { reject(pmError('UPSTREAM_ERROR', '请求超时: ' + full, { retryable: true })); };
      try {
        xhr.send(body === undefined ? null : body);
      } catch (e) {
        reject(pmError('UPSTREAM_ERROR', '请求发送失败: ' + e));
      }
    });
  }

  function parseJson(text, url) {
    if (text == null || text === '') return null;
    try {
      return JSON.parse(text);
    } catch (e) {
      var err = pmError('PARSE_ERROR', '响应不是合法 JSON: ' + url);
      err.bodySnippet = String(text).slice(0, 200);
      throw err;
    }
  }

  /**
   * 统一请求入口，始终返回 `{ status, headers, data }`。
   * `opts.responseType` 决定 `data` 的形态：`json`（默认）/ `text` / `base64`。
   */
  function httpRequest(method, url, opts) {
    checkPermission('network', 'ctx.http');
    var o = {};
    if (opts) {
      for (var k in opts) {
        if (has(opts, k)) o[k] = opts[k];
      }
    }
    var responseType = o.responseType || 'json';
    if (responseType !== 'json' && responseType !== 'text' && responseType !== 'base64') {
      return Promise.reject(pmError('UNSUPPORTED', '不支持的 responseType: ' + responseType + '，可选 json / text / base64'));
    }
    var binary = responseType === 'base64';
    var redirect = o.redirect || 'follow';
    if (redirect !== 'follow' && redirect !== 'manual') {
      return Promise.reject(pmError('UNSUPPORTED', '不支持的 redirect: ' + redirect + '，可选 follow / manual'));
    }
    o.redirect = redirect;
    o.withHeaders = true;
    var verb = String(method || 'GET').toUpperCase();
    var pending = binary ? httpBinary(verb, url, o) : httpText(verb, url, o);
    return pending.then(function (res) {
      var data;
      if (binary) {
        data = res.bytes;
      } else if (responseType === 'text') {
        data = res.text;
      } else {
        data = parseJson(res.text, url);
      }
      return { status: res.status, headers: res.headers, data: data };
    });
  }

  var http = {
    /** GET，返回 `{ status, headers, data }`。 */
    get: function (url, opts) { return httpRequest('GET', url, opts); },
    /**
     * POST，返回 `{ status, headers, data }`。
     * body 为对象时默认序列化为 JSON；`opts.form` 为 true 时编码为 x-www-form-urlencoded。
     */
    post: function (url, body, opts) {
      var o = {};
      if (opts) {
        for (var k in opts) {
          if (has(opts, k)) o[k] = opts[k];
        }
      }
      o.body = body;
      return httpRequest('POST', url, o);
    },
    /** 逃生口：任意方法，参数与返回同 get/post。 */
    request: function (method, url, opts) { return httpRequest(method, url, opts); }
  };

  // 加密统一走宿主桥（call 同步调用 Dart 侧 LxCrypto），不在 QuickJS 里
  // 重复实现算法。
  var PM_B64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';

  function pmUtf8ToB64(text) {
    var bytes = [];
    for (var i = 0; i < text.length; i += 1) {
      var c = text.charCodeAt(i);
      if (c < 0x80) {
        bytes.push(c);
      } else if (c < 0x800) {
        bytes.push(0xc0 | (c >> 6), 0x80 | (c & 63));
      } else if (c >= 0xd800 && c <= 0xdbff) {
        var c2 = text.charCodeAt(i + 1);
        i += 1;
        var cp = 0x10000 + ((c - 0xd800) << 10) + (c2 - 0xdc00);
        bytes.push(0xf0 | (cp >> 18), 0x80 | ((cp >> 12) & 63), 0x80 | ((cp >> 6) & 63), 0x80 | (cp & 63));
      } else {
        bytes.push(0xe0 | (c >> 12), 0x80 | ((c >> 6) & 63), 0x80 | (c & 63));
      }
    }
    var out = '';
    for (var j = 0; j < bytes.length; j += 3) {
      var b0 = bytes[j];
      var b1 = bytes[j + 1];
      var b2 = bytes[j + 2];
      out += PM_B64.charAt(b0 >> 2);
      out += PM_B64.charAt(((b0 & 3) << 4) | ((b1 === undefined ? 0 : b1) >> 4));
      out += b1 === undefined ? '=' : PM_B64.charAt(((b1 & 15) << 2) | ((b2 === undefined ? 0 : b2) >> 6));
      out += b2 === undefined ? '=' : PM_B64.charAt(b2 & 63);
    }
    return out;
  }

  function pmB64ToBytes(b64) {
    var clean = String(b64).replace(/[^A-Za-z0-9+/=]/g, '');
    var bytes = [];
    for (var i = 0; i < clean.length; i += 4) {
      var c2 = clean.charAt(i + 2);
      var c3 = clean.charAt(i + 3);
      var n = (PM_B64.indexOf(clean.charAt(i)) << 18) |
        (PM_B64.indexOf(clean.charAt(i + 1)) << 12) |
        ((c2 && c2 !== '=' ? PM_B64.indexOf(c2) : 0) << 6) |
        (c3 && c3 !== '=' ? PM_B64.indexOf(c3) : 0);
      bytes.push((n >> 16) & 255);
      if (c2 && c2 !== '=') bytes.push((n >> 8) & 255);
      if (c3 && c3 !== '=') bytes.push(n & 255);
    }
    return bytes;
  }

  function pmB64ToUtf8(b64) {
    var bytes = pmB64ToBytes(b64);
    var out = '';
    for (var i = 0; i < bytes.length;) {
      var b = bytes[i];
      i += 1;
      if (b < 0x80) {
        out += String.fromCharCode(b);
      } else if (b >= 0xc0 && b < 0xe0) {
        out += String.fromCharCode(((b & 31) << 6) | (bytes[i] & 63));
        i += 1;
      } else if (b >= 0xe0 && b < 0xf0) {
        out += String.fromCharCode(((b & 15) << 12) | ((bytes[i] & 63) << 6) | (bytes[i + 1] & 63));
        i += 2;
      } else {
        var cp = ((b & 7) << 18) | ((bytes[i] & 63) << 12) | ((bytes[i + 1] & 63) << 6) | (bytes[i + 2] & 63);
        i += 3;
        cp -= 0x10000;
        out += String.fromCharCode(0xd800 + (cp >> 10), 0xdc00 + (cp & 1023));
      }
    }
    return out;
  }

  function pmB64ToHex(b64) {
    var bytes = pmB64ToBytes(b64);
    var out = '';
    for (var i = 0; i < bytes.length; i += 1) {
      out += (bytes[i] < 16 ? '0' : '') + bytes[i].toString(16);
    }
    return out;
  }

  function pmBytesToB64(bytes) {
    var out = '';
    for (var i = 0; i < bytes.length; i += 3) {
      var b0 = bytes[i];
      var b1 = bytes[i + 1];
      var b2 = bytes[i + 2];
      out += PM_B64.charAt(b0 >> 2);
      out += PM_B64.charAt(((b0 & 3) << 4) | ((b1 === undefined ? 0 : b1) >> 4));
      out += b1 === undefined ? '=' : PM_B64.charAt(((b1 & 15) << 2) | ((b2 === undefined ? 0 : b2) >> 6));
      out += b2 === undefined ? '=' : PM_B64.charAt(b2 & 63);
    }
    return out;
  }

  function pmCallBridge(name, payload) {
    if (name === 'LxZlib') {
      var out = __pomelo_call_data('zlib', payload && payload.op, {
        data: payload && payload.data
      });
      return JSON.stringify({ data: out });
    }
    var map = {
      lxMd5: ['crypto', 'md5'],
      lxSha1: ['crypto', 'sha1'],
      lxAesEncrypt: ['crypto', 'aesEncrypt'],
      lxAesDecrypt: ['crypto', 'aesDecrypt'],
      lxRsaEncrypt: ['crypto', 'rsaEncrypt']
    };
    var m = map[name];
    if (!m) throw new Error('未知桥接：' + name);
    var res = __pomelo_call_data(m[0], m[1], payload);
    if (res === undefined || res === null) throw new Error('加密桥无响应：' + name);
    return res;
  }

  var crypto = {
    /** 文本 MD5，返回 hex。 */
    md5: function (text) {
      return pmCallBridge('lxMd5', { data: pmUtf8ToB64(String(text)) });
    },
    /** 文本 SHA-1，返回 hex。 */
    sha1: function (text) {
      return pmCallBridge('lxSha1', { data: pmUtf8ToB64(String(text)) });
    },
    /** AES 加密文本，返回 base64 密文；mode 默认 aes-128-cbc。 */
    aesEncrypt: function (text, key, iv, mode) {
      return pmCallBridge('lxAesEncrypt', {
        data: pmUtf8ToB64(String(text)),
        mode: mode || 'aes-128-cbc',
        key: pmUtf8ToB64(String(key)),
        iv: pmUtf8ToB64(String(iv || ''))
      });
    },
    /** AES 解密 base64 密文，返回明文文本。 */
    aesDecrypt: function (dataB64, key, iv, mode) {
      var out = pmCallBridge('lxAesDecrypt', {
        data: String(dataB64),
        mode: mode || 'aes-128-cbc',
        key: pmUtf8ToB64(String(key)),
        iv: pmUtf8ToB64(String(iv || ''))
      });
      return pmB64ToUtf8(out);
    },
    /** RSA PKCS#1 加密文本，返回 base64。 */
    rsaEncrypt: function (text, pem) {
      return pmCallBridge('lxRsaEncrypt', {
        data: pmUtf8ToB64(String(text)),
        key: String(pem)
      });
    },
    /** RSA PKCS#1 加密文本，返回 hex（部分接口要求）。 */
    rsaEncryptHex: function (text, pem) {
      return pmB64ToHex(crypto.rsaEncrypt(text, pem));
    },
    /** base64 → 字节数组。处理二进制格式（如加密的歌词文件）时用。 */
    b64ToBytes: pmB64ToBytes,
    /** 字节数组 → base64。 */
    bytesToB64: pmBytesToB64
  };

  // 压缩/解压。复用 LX 兼容层已有的 LxZlib 原生桥，不新增宿主能力。
  //
  // 用途：酷狗 KRC 歌词是「异或 + zlib」的二进制，插件拿到 base64 密文后
  // 必须自己解压才能拿到明文。没有这个能力时只能用服务端的 decode 参数，
  // 但酷狗服务端并不理会该参数，始终返回密文。
  //
  // 入参与返回值都是 base64 字符串，避免字节数组跨 JS/Dart 边界的编码问题。
  var zlib = {
    /** 解压 base64 数据，返回 base64 结果。自动识别 gzip 与 zlib 头。 */
    inflate: function (dataB64) {
      var res = pmCallBridge('LxZlib', {
        op: 'inflate',
        data: String(dataB64)
      });
      var parsed = null;
      try { parsed = JSON.parse(res); } catch (e) {}
      if (!parsed || parsed.error) {
        throw new Error((parsed && parsed.error) || 'zlib inflate 失败');
      }
      return parsed.data;
    },
    /** 压缩 base64 数据，返回 base64 结果。 */
    deflate: function (dataB64) {
      var res = pmCallBridge('LxZlib', {
        op: 'deflate',
        data: String(dataB64)
      });
      var parsed = null;
      try { parsed = JSON.parse(res); } catch (e) {}
      if (!parsed || parsed.error) {
        throw new Error((parsed && parsed.error) || 'zlib deflate 失败');
      }
      return parsed.data;
    },
    /** base64 → UTF-8 文本。 */
    b64ToUtf8: pmB64ToUtf8,
    /** UTF-8 文本 → base64。 */
    utf8ToB64: pmUtf8ToB64
  };

  function cachePrefix(sourceKey) {
    return state.pluginId + ':' + (sourceKey || '') + ':';
  }

  function makeCache(sourceKey) {
    var store = globalThis.__pm_cache = globalThis.__pm_cache || {};
    var prefix = cachePrefix(sourceKey);
    // 插件是不可信代码：没有上限时，大量不同 key 或 ttl<=0 的写入会把
    // QuickJS 堆推到 memoryLimit，之后所有方法都开始报 OOM。这里按前缀
    // 限制条目数，超出后按插入顺序淘汰最旧的（对象键保持插入序）。
    var MAX_ENTRIES = 256;
    function enforceLimit() {
      var keys = [];
      for (var k in store) {
        if (has(store, k) && k.indexOf(prefix) === 0) keys.push(k);
      }
      if (keys.length <= MAX_ENTRIES) return;
      var drop = keys.length - MAX_ENTRIES;
      for (var i = 0; i < drop; i++) delete store[keys[i]];
    }
    return {
      get: function (key) {
        checkPermission('cache', 'ctx.cache.get');
        var hit = store[prefix + key];
        if (!hit) return undefined;
        if (hit.expireAt && hit.expireAt <= Date.now()) {
          delete store[prefix + key];
          return undefined;
        }
        return hit.value;
      },
      set: function (key, value, ttlMs) {
        checkPermission('cache', 'ctx.cache.set');
        if (typeof key !== 'string' || key.length > 128) {
          throw new Error('cache key 必须是 ≤128 字符的字符串');
        }
        try { JSON.stringify(value); } catch (e) {
          throw new Error('cache value 必须可 JSON 序列化');
        }
        store[prefix + key] = {
          value: value,
          expireAt: ttlMs && ttlMs > 0 ? Date.now() + ttlMs : 0
        };
        enforceLimit();
      },
      getOrSet: function (key, ttlMs, factory) {
        checkPermission('cache', 'ctx.cache.getOrSet');
        var self = this;
        var hit = self.get(key);
        if (hit !== undefined) return Promise.resolve(hit);
        return Promise.resolve()
          .then(function () { return factory(); })
          .then(function (value) { self.set(key, value, ttlMs); return value; });
      },
      remove: function (key) {
        checkPermission('cache', 'ctx.cache.remove');
        delete store[prefix + key];
      },
      clear: function () {
        checkPermission('cache', 'ctx.cache.clear');
        for (var k in store) {
          if (has(store, k) && k.indexOf(prefix) === 0) delete store[k];
        }
      }
    };
  }

  // 持久化存储：宿主按插件 id 落盘，这里只做同步转发与错误封装。
  function pmStorageRequest(payload) {
    try {
      JSON.stringify(payload);
    } catch (e) {
      throw pmError('STORAGE_ERROR', 'value 必须是 JSON 可序列化值');
    }
    try {
      return __pomelo_call_data('storage', payload.op, payload);
    } catch (e) {
      throw pmError(
        (e && e.code) || 'STORAGE_ERROR',
        (e && e.message) || '存储操作失败'
      );
    }
  }

  var storage = {
    get: function (key) {
      checkPermission('storage', 'ctx.storage.get');
      if (key === undefined || key === null) throw pmError('STORAGE_ERROR', 'key 不能为空');
      return pmStorageRequest({ op: 'get', key: String(key) });
    },
    set: function (key, value) {
      checkPermission('storage', 'ctx.storage.set');
      if (key === undefined || key === null) throw pmError('STORAGE_ERROR', 'key 不能为空');
      if (value === undefined) throw pmError('STORAGE_ERROR', 'value 必须是 JSON 可序列化值');
      return pmStorageRequest({ op: 'set', key: String(key), value: value });
    },
    remove: function (key) {
      checkPermission('storage', 'ctx.storage.remove');
      if (key === undefined || key === null) throw pmError('STORAGE_ERROR', 'key 不能为空');
      return pmStorageRequest({ op: 'remove', key: String(key) });
    },
    keys: function () {
      checkPermission('storage', 'ctx.storage.keys');
      return pmStorageRequest({ op: 'keys' }) || [];
    },
    clear: function () {
      checkPermission('storage', 'ctx.storage.clear');
      pmStorageRequest({ op: 'clear' });
    }
  };

  function sanitizeSettings(config, raw) {    var out = {};
    var schema = (config && Array.isArray(config.settings)) ? config.settings : [];
    for (var i = 0; i < schema.length; i++) {
      var item = schema[i];
      if (!item || typeof item.key !== 'string') continue;
      if (raw && has(raw, item.key) && raw[item.key] !== undefined && raw[item.key] !== null && raw[item.key] !== '') {
        out[item.key] = raw[item.key];
      } else if (has(item, 'default')) {
        out[item.key] = item['default'];
      }
    }
    return out;
  }

  globalThis.__pm_makeCtx = function (sourceKey) {
    var config = state.defs.length === 1 ? state.defs[0] : {};
    var ctx = {
      settings: sanitizeSettings(config, state.settings || {}),
      host: state.host,
      sourceKey: sourceKey == null ? undefined : sourceKey,
      http: http,
      crypto: crypto,
      zlib: zlib,
      cache: makeCache(sourceKey || ''),
      storage: storage,
      log: {
        info: function () { try { push('log', { tag: 'plugin', level: 'info', message: JSON.stringify(['info'].concat([].slice.call(arguments))) }); } catch (e) {} },
        warn: function () { try { push('log', { tag: 'plugin', level: 'warn', message: JSON.stringify(['warn'].concat([].slice.call(arguments))) }); } catch (e) {} },
        error: function () { try { push('log', { tag: 'plugin', level: 'error', message: JSON.stringify(['error'].concat([].slice.call(arguments))) }); } catch (e) {} }
      },
      error: pmError
    };
    // auth 用取值器包一层，读取时才判定权限（插件可能拿到 ctx 却不读凭证）。
    Object.defineProperty(ctx, 'auth', {
      enumerable: true,
      get: function () {
        checkPermission('auth', 'ctx.auth');
        return state.auth || null;
      }
    });
    return ctx;
  };

  var namespace = {
    version: '1',
    definePlugin: function (config) {
      state.defs.push(config);
    }
  };

  Object.defineProperty(globalThis, 'pm', {
    value: namespace,
    writable: false,
    configurable: false
  });
})();
''';
  }

  /// 读取声明后的反射脚本：返回 null 表示没有调用过 definePlugin。
  static final String reflect =
      '''
(function () {
  var s = globalThis.__pm_state;
  if (!s || !Array.isArray(s.defs) || s.defs.length === 0) return null;
  var c = s.defs.length === 1 ? s.defs[0] : null;
  var implemented = [];
  var names = ${jsonEncode([...methods, ...loginMethods, ...optionalMethods])};
  if (c) {
    for (var i = 0; i < names.length; i++) {
      if (typeof c[names[i]] === 'function') implemented.push(names[i]);
    }
  }
  var exportsTouched = false;
  try {
    var m = globalThis.__pluginModule && globalThis.__pluginModule.exports;
    exportsTouched = !!(m && typeof m === 'object' && Object.keys(m).length > 0);
  } catch (e) {}
  return {
    count: s.defs.length,
    implementedMethods: implemented,
    moduleExportsTouched: exportsTouched,
    config: c
  };
})()
''';
}
