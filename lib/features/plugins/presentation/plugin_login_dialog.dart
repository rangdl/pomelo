/// 插件登录弹窗。
///
/// 从 `plugin_detail_screen.dart` 拆出：登录是带扫码轮询与多步骤状态的
/// 独立状态机，与插件详情页的展示无关。对话框自己订阅运行时 provider，
/// 避免轮询期间实例被回收。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../runtime/pomelo_plugin_runtime.dart';
import 'plugin_providers.dart';

class LoginOutcome {
  const LoginOutcome.result(this.result) : logout = false;
  const LoginOutcome.logout() : result = null, logout = true;

  final Map<String, dynamic>? result;
  final bool logout;
}

/// 通用登录弹窗：按插件声明的 login.methods 渲染二维码 / 表单 / 授权页，
/// 统一驱动 loginStart / loginAction / loginPoll 状态机。
class LoginDialog extends ConsumerStatefulWidget {
  const LoginDialog({
    super.key,
    required this.pluginId,
    required this.methods,
    required this.loggedIn,
    this.profile,
  });

  /// 由弹窗自己订阅 `pluginRuntimeProvider` 取运行时。
  final String pluginId;
  final List<Map<String, dynamic>> methods;
  final bool loggedIn;
  final Map<String, dynamic>? profile;

  @override
  ConsumerState<LoginDialog> createState() => LoginDialogState();
}

class LoginDialogState extends ConsumerState<LoginDialog> {
  Timer? _timer;
  Map<String, dynamic>? _method;
  List<Map<String, dynamic>> _fields = const [];
  List<Map<String, dynamic>> _actions = const [];
  final _controllers = <String, TextEditingController>{};
  String? _session;
  String? _image;
  String _message = '';
  bool _loading = false;
  bool _busy = false;

  /// 本次登录使用的运行时。
  ///
  /// 由本弹窗通过 `ref.watch` 订阅 provider 取得：订阅关系存在时 provider
  /// 不会被回收，扫码轮询可以安全地持续几十秒。早前是父页面 `ref.read`
  /// 取出实例传进来，provider 一旦被 invalidate，轮询就会打到已释放的实例。
  PomeloPluginRuntime? _runtime;

  @override
  void initState() {
    super.initState();
    // 订阅一次即可；build 里的 watch 保证 provider 存活。
    _runtime = ref.read(pluginRuntimeProvider(widget.pluginId)).value;
  }

  @override
  void dispose() {
    _timer?.cancel();
    for (final c in _controllers.values) {
      c.dispose();
    }
    super.dispose();
  }

  List<Map<String, dynamic>> _asList(dynamic value) => value is List
      ? value.whereType<Map>().map((e) => e.cast<String, dynamic>()).toList()
      : const [];

  Map<String, String> _inputs() {
    final out = <String, String>{};
    for (final f in _fields) {
      final key = '${f['key'] ?? ''}';
      if (key.isEmpty) continue;
      out[key] = _controllers[key]?.text.trim() ?? '';
    }
    return out;
  }

  void _setupFields(List<Map<String, dynamic>> fields) {
    _fields = fields;
    for (final f in fields) {
      final key = '${f['key'] ?? ''}';
      if (key.isEmpty) continue;
      _controllers.putIfAbsent(key, () => TextEditingController());
    }
  }

  void _selectMethod(Map<String, dynamic> method) {
    _timer?.cancel();
    _image = null;
    _session = null;
    _message = '';
    _method = method;
    _actions = _asList(method['actions']);
    _setupFields(_asList(method['fields']));
    if ('${method['type']}' == 'qr') {
      _start('${method['id']}');
    } else {
      setState(() {});
    }
  }

  Future<void> _start(String methodId) async {
    setState(() {
      _busy = true;
      _loading = true;
      _message = '正在发起登录...';
    });
    try {
      final runtime = _runtime;
      if (runtime == null) return;
      final raw = await runtime.invoke('loginStart', [
        {'method': methodId, 'inputs': _inputs()},
      ]);
      if (!mounted) return;
      _handle(raw as Map);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _loading = false;
        _message = '登录失败：$e';
      });
    }
  }

  Future<void> _submit() async {
    final method = _method;
    if (method == null) return;
    if (_session != null && _session!.isNotEmpty) {
      await _action('submit');
    } else {
      await _start('${method['id']}');
    }
  }

  Future<void> _action(String action) async {
    if (_method == null) return;
    setState(() {
      _busy = true;
      _loading = true;
    });
    try {
      final runtime = _runtime;
      if (runtime == null) return;
      final raw = await runtime.invoke('loginAction', [
        {'session': _session ?? '', 'action': action, 'inputs': _inputs()},
      ]);
      if (!mounted) return;
      _handle(raw as Map);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _loading = false;
        _message = '操作失败：$e';
      });
    }
  }

  void _handle(Map raw) {
    final map = raw.cast<String, dynamic>();
    final status = '${map['status'] ?? ''}';
    final method = _method;
    final interval = method?['pollIntervalMs'] is num
        ? (method!['pollIntervalMs'] as num).toInt()
        : 2000;

    switch (status) {
      case 'confirmed':
        _timer?.cancel();
        Navigator.pop(context, LoginOutcome.result(map));
        return;
      case 'expired':
        _timer?.cancel();
        setState(() {
          _busy = false;
          _loading = false;
          _message = '${map['message'] ?? '已过期，请刷新后重试'}';
        });
        return;
      case 'error':
        _timer?.cancel();
        setState(() {
          _busy = false;
          _loading = false;
          _message = '${map['message'] ?? '登录失败'}';
        });
        return;
      case 'need_input':
      case 'need_action':
        final fields = _asList(map['fields']);
        if (fields.isNotEmpty) _setupFields(fields);
        final actions = _asList(map['actions']);
        if (actions.isNotEmpty) _actions = actions;
        setState(() {
          _busy = false;
          _loading = false;
          _message = '${map['message'] ?? ''}';
        });
        return;
      default:
        // waiting / scanned
        _session = '${map['session'] ?? _session ?? ''}';
        final image = '${map['image'] ?? ''}';
        if (image.isNotEmpty) _image = image;
        setState(() {
          _busy = false;
          _loading = false;
          _message = '${map['message'] ?? ''}';
        });
        _timer?.cancel();
        if (_session != null && _session!.isNotEmpty) {
          _timer = Timer.periodic(
            Duration(milliseconds: interval),
            (_) => _poll(),
          );
        }
    }
  }

  Future<void> _poll() async {
    final session = _session;
    if (session == null || session.isEmpty) return;
    try {
      final runtime = _runtime;
      if (runtime == null) return;
      final raw = await runtime.invoke('loginPoll', [
        {'session': session},
      ]);
      if (!mounted) return;
      _handle(raw as Map);
    } catch (_) {
      // 单次轮询失败忽略，下一轮继续。
    }
  }

  Future<void> _openUrl(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null) return;
    try {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {
      // 无法打开时静默。
    }
  }

  Widget _fieldWidget(Map<String, dynamic> field) {
    final key = '${field['key'] ?? ''}';
    final type = '${field['type'] ?? 'string'}';
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: TextField(
        controller: _controllers[key],
        obscureText: type == 'secret',
        keyboardType: type == 'number'
            ? TextInputType.number
            : (type == 'tel' ? TextInputType.phone : TextInputType.text),
        decoration: InputDecoration(
          labelText: '${field['label'] ?? key}',
          hintText: field['placeholder'] == null
              ? null
              : '${field['placeholder']}',
        ),
      ),
    );
  }

  Widget _body() {
    if (widget.loggedIn && _method == null) {
      final nickname = '${widget.profile?['nickname'] ?? ''}'.trim();
      final userId = '${widget.profile?['userId'] ?? ''}'.trim();
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.account_circle_rounded, size: 64),
          const SizedBox(height: 12),
          Text(
            nickname.isNotEmpty ? nickname : '已登录',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          if (userId.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text('用户 $userId', style: Theme.of(context).textTheme.bodySmall),
          ],
        ],
      );
    }

    final method = _method;
    if (method == null) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final m in widget.methods)
            ListTile(
              leading: Icon(
                m['type'] == 'qr'
                    ? Icons.qr_code_2_rounded
                    : (m['type'] == 'oauth'
                          ? Icons.open_in_browser_rounded
                          : Icons.password_rounded),
              ),
              title: Text('${m['label'] ?? m['id']}'),
              subtitle: '${m['description'] ?? ''}'.isEmpty
                  ? null
                  : Text('${m['description']}'),
              trailing: const Icon(Icons.chevron_right_rounded),
              onTap: _busy ? null : () => _selectMethod(m),
            ),
        ],
      );
    }

    final isQr = '${method['type']}' == 'qr';
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (widget.methods.length > 1)
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              onPressed: _busy
                  ? null
                  : () {
                      _timer?.cancel();
                      setState(() {
                        _method = null;
                        _image = null;
                        _session = null;
                        _message = '';
                      });
                    },
              child: const Text('‹ 其它方式'),
            ),
          ),
        if (isQr) ...[
          if (_loading)
            const SizedBox(
              width: 220,
              height: 220,
              child: Center(child: CircularProgressIndicator()),
            )
          else if (_image != null && _image!.isNotEmpty)
            Center(child: _QrImage(dataUrl: _image!))
          else
            const SizedBox(
              width: 220,
              height: 220,
              child: Center(child: Icon(Icons.qr_code_2_rounded, size: 64)),
            ),
          const SizedBox(height: 8),
          TextButton(
            onPressed: _busy ? null : () => _start('${method['id']}'),
            child: const Text('刷新二维码'),
          ),
        ] else ...[
          if ('${method['type']}' == 'oauth' &&
              '${method['authorizeUrl'] ?? ''}'.isNotEmpty)
            TextButton(
              onPressed: () => _openUrl('${method['authorizeUrl']}'),
              child: const Text('打开授权页'),
            ),
          for (final f in _fields) _fieldWidget(f),
          const SizedBox(height: 12),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              for (final a in _actions)
                TextButton(
                  onPressed: _busy ? null : () => _action('${a['id']}'),
                  child: Text('${a['label'] ?? a['id']}'),
                ),
              const SizedBox(width: 8),
              FilledButton(
                onPressed: _busy ? null : _submit,
                child: _busy
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Text('登录'),
              ),
            ],
          ),
        ],
        if (_message.isNotEmpty) ...[
          const SizedBox(height: 8),
          Text(_message, textAlign: TextAlign.center),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    // 必须 watch：订阅关系存在期间 provider 不会被回收，
    // 扫码轮询（默认 2s 一次，可能持续几十秒）才能一直打到同一个运行时实例。
    _runtime = ref.watch(pluginRuntimeProvider(widget.pluginId)).value;
    final showAccount = widget.loggedIn && _method == null;
    return AlertDialog(
      title: Text(showAccount ? '账号' : '登录'),
      content: SingleChildScrollView(child: _body()),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
        if (showAccount)
          TextButton(
            onPressed: () =>
                Navigator.pop(context, const LoginOutcome.logout()),
            child: const Text('退出登录'),
          ),
      ],
    );
  }
}

class _QrImage extends StatelessWidget {
  const _QrImage({required this.dataUrl});

  final String dataUrl;

  @override
  Widget build(BuildContext context) {
    final index = dataUrl.indexOf(',');
    final encoded = index >= 0 ? dataUrl.substring(index + 1) : dataUrl;
    try {
      final bytes = base64Decode(encoded);
      return Image.memory(
        Uint8List.fromList(bytes),
        width: 220,
        height: 220,
        fit: BoxFit.contain,
        gaplessPlayback: true,
      );
    } catch (_) {
      return const SizedBox(
        width: 220,
        height: 220,
        child: Center(child: Text('二维码解析失败')),
      );
    }
  }
}
