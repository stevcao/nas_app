import 'dart:async';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'nas_api.dart';
import 'workspace.dart';
import 'app_preferences.dart';

const navy = Color(0xFF132837);
const teal = Color(0xFF006F62);
const canvas = Color(0xFFF4F7F8);

void main() => runApp(const NasApp());

class NasApp extends StatefulWidget {
  const NasApp({super.key});

  @override
  State<NasApp> createState() => _NasAppState();
}

class _NasAppState extends State<NasApp> {
  final prefs = AppPreferences();
  @override
  void initState() {
    super.initState();
    unawaited(prefs.restore());
  }

  @override
  Widget build(BuildContext context) {
    final colors = ColorScheme.fromSeed(
      seedColor: teal,
    ).copyWith(primary: teal, surface: Colors.white, onSurface: navy);
    return PreferencesScope(
      preferences: prefs,
      child: ListenableBuilder(
        listenable: prefs,
        builder: (context, _) => MaterialApp(
          themeMode: prefs.theme,
          darkTheme: ThemeData(
            colorScheme: ColorScheme.fromSeed(
              seedColor: teal,
              brightness: Brightness.dark,
            ),
            inputDecorationTheme: const InputDecorationTheme(
              border: OutlineInputBorder(),
              filled: true,
            ),
          ),
          title: 'NAS 存储',
          debugShowCheckedModeBanner: false,
          theme: ThemeData(
            colorScheme: colors,
            scaffoldBackgroundColor: canvas,
            inputDecorationTheme: const InputDecorationTheme(
              border: OutlineInputBorder(),
              filled: true,
              fillColor: Colors.white,
            ),
          ),
          home: const AccessPage(),
        ),
      ),
    );
  }
}

class AccessPage extends StatefulWidget {
  const AccessPage({super.key});

  @override
  State<AccessPage> createState() => _AccessPageState();
}

class _AccessPageState extends State<AccessPage> {
  final _form = GlobalKey<FormState>();
  final _address = TextEditingController();
  final _username = TextEditingController();
  final _password = TextEditingController();
  final _nickname = TextEditingController();
  final _invitation = TextEditingController();
  NasApi? _api;
  bool _register = false;
  bool _busy = false;
  bool _hidePassword = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_restoreAddress());
  }

  Future<void> _restoreAddress() async {
    try {
      final address = await SharedPreferencesAsync().getString('nas.server');
      if (mounted && _address.text.isEmpty && address != null) {
        _address.text = address;
      }
    } catch (_) {
      // The NAS can still be used when device preferences are unavailable.
    }
  }

  Future<void> _submit() async {
    if (_busy || !_form.currentState!.validate()) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _busy = true;
      _error = null;
    });
    NasApi? candidate;
    try {
      final api = _api;
      if (api == null) {
        final server = parseServer(_address.text);
        candidate = NasApi(server);
        await candidate.check();
        if (!mounted) return;
        _api = candidate;
        candidate = null;
        try {
          await SharedPreferencesAsync().setString(
            'nas.server',
            server.toString(),
          );
        } catch (_) {
          // An unavailable local preference does not prevent signing in.
        }
      } else {
        await api.signIn(
          _username.text.trim(),
          _password.text,
          name: _register ? _nickname.text.trim() : null,
          invitation: _register ? _invitation.text.trim() : null,
        );
        if (!mounted) return;
        _password.clear();
        _invitation.clear();
      }
    } catch (error) {
      if (mounted) _error = showError(error);
    } finally {
      candidate?.close();
      if (mounted) setState(() => _busy = false);
    }
  }

  void _leaveWorkspace(String? notice) {
    _api?.forgetAccount();
    setState(() {
      _register = false;
      _error = notice;
    });
  }

  void _changeServer() {
    _api?.close();
    setState(() {
      _api = null;
      _error = null;
      _register = false;
    });
    _password.clear();
    _invitation.clear();
  }

  @override
  void dispose() {
    for (final controller in [
      _address,
      _username,
      _password,
      _nickname,
      _invitation,
    ]) {
      controller.dispose();
    }
    _api?.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final api = _api;
    if (api != null && api.account != null) {
      return NasWorkspace(api: api, onExit: _leaveWorkspace);
    }
    final connecting = api == null;
    final title = connecting ? '连接 NAS' : (_register ? '接受邀请' : '登录 NAS');
    final action = connecting ? '检查连接' : (_register ? '注册并登录' : '登录');
    return Scaffold(
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, constraints) {
            final wide = constraints.maxWidth >= 800;
            final form = SingleChildScrollView(
              padding: EdgeInsets.symmetric(
                horizontal: wide ? 48 : 24,
                vertical: 36,
              ),
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 420),
                  child: AutofillGroup(
                    child: Form(
                      key: _form,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (!wide) ...[
                            const Align(
                              alignment: Alignment.centerLeft,
                              child: NasMark(),
                            ),
                            const SizedBox(height: 30),
                          ],
                          Text(
                            title,
                            style: Theme.of(context).textTheme.headlineMedium
                                ?.copyWith(fontWeight: FontWeight.w800),
                          ),
                          const SizedBox(height: 10),
                          Text(
                            connecting
                                ? '输入存储服务地址。设备需要能访问 NAS 所在的局域网。'
                                : api.server.toString(),
                            style: TextStyle(
                              color: Theme.of(
                                context,
                              ).colorScheme.onSurfaceVariant,
                            ),
                          ),
                          if (connecting &&
                              _address.text.startsWith('http://')) ...[
                            const SizedBox(height: 8),
                            const Text('HTTP 会以明文发送账号凭据。联调以外请使用 HTTPS。'),
                          ],
                          const SizedBox(height: 28),
                          if (connecting)
                            _field(
                              _address,
                              'NAS 地址',
                              hint: 'https://nas.example.com',
                              url: true,
                              last: true,
                            )
                          else ...[
                            _field(
                              _username,
                              '账号',
                              autofill: [AutofillHints.username],
                            ),
                            if (_register) ...[
                              const SizedBox(height: 14),
                              _field(_nickname, '显示名称'),
                              const SizedBox(height: 14),
                              _field(_invitation, '邀请码'),
                            ],
                            const SizedBox(height: 14),
                            _field(
                              _password,
                              '密码',
                              password: true,
                              last: true,
                              autofill: [
                                _register
                                    ? AutofillHints.newPassword
                                    : AutofillHints.password,
                              ],
                            ),
                          ],
                          if (_error case final error?) ...[
                            const SizedBox(height: 16),
                            Semantics(
                              liveRegion: true,
                              child: Text(
                                error,
                                style: TextStyle(
                                  color: Theme.of(context).colorScheme.error,
                                ),
                              ),
                            ),
                          ],
                          const SizedBox(height: 22),
                          FilledButton(
                            onPressed: _busy ? null : _submit,
                            child: Padding(
                              padding: const EdgeInsets.symmetric(vertical: 13),
                              child: _busy
                                  ? const SizedBox.square(
                                      dimension: 20,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                      ),
                                    )
                                  : Text(action),
                            ),
                          ),
                          if (!connecting)
                            Wrap(
                              alignment: WrapAlignment.spaceBetween,
                              children: [
                                TextButton(
                                  onPressed: _busy
                                      ? null
                                      : () => setState(() {
                                          _register = !_register;
                                          _error = null;
                                        }),
                                  child: Text(
                                    _register ? '已有账号？去登录' : '有邀请码？去注册',
                                  ),
                                ),
                                TextButton(
                                  onPressed: _busy ? null : _changeServer,
                                  child: const Text('更换 NAS'),
                                ),
                              ],
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            );
            if (!wide) return form;
            return Row(
              children: [
                Expanded(
                  flex: 4,
                  child: Container(
                    width: double.infinity,
                    height: double.infinity,
                    color: navy,
                    padding: const EdgeInsets.all(42),
                    child: const Align(
                      alignment: Alignment.centerLeft,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          NasMark(dark: true),
                          SizedBox(height: 28),
                          Text(
                            '访问局域网中的个人空间与共享文件。',
                            style: TextStyle(
                              color: Color(0xFFC3D8DC),
                              fontSize: 17,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                Expanded(flex: 6, child: Center(child: form)),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _field(
    TextEditingController controller,
    String label, {
    String? hint,
    bool password = false,
    bool url = false,
    bool last = false,
    List<String>? autofill,
  }) => TextFormField(
    controller: controller,
    enabled: !_busy,
    obscureText: password && _hidePassword,
    autofillHints: autofill,
    keyboardType: url ? TextInputType.url : null,
    autocorrect: !password && !url,
    textInputAction: last ? TextInputAction.done : TextInputAction.next,
    onFieldSubmitted: last ? (_) => _submit() : null,
    validator: (value) {
      if (value == null || value.trim().isEmpty) return '请输入$label';
      if (password && _register && value.runes.length < 12) {
        return '密码至少需要 12 个字符';
      }
      return null;
    },
    onChanged: url ? (_) => setState(() {}) : null,
    decoration: InputDecoration(
      labelText: label,
      hintText: hint,
      suffixIcon: password
          ? IconButton(
              tooltip: _hidePassword ? '显示密码' : '隐藏密码',
              icon: Icon(
                _hidePassword
                    ? Icons.visibility_outlined
                    : Icons.visibility_off_outlined,
              ),
              onPressed: () => setState(() => _hidePassword = !_hidePassword),
            )
          : null,
    ),
  );
}

class NasMark extends StatelessWidget {
  const NasMark({super.key, this.dark = false});
  final bool dark;

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      DecoratedBox(
        decoration: BoxDecoration(
          color: dark ? const Color(0xFFAAE9DC) : teal,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Icon(
            Icons.dns_outlined,
            color: dark ? navy : Colors.white,
            size: 22,
          ),
        ),
      ),
      const SizedBox(width: 12),
      Text(
        'NAS 存储',
        style: TextStyle(
          color: dark ? Colors.white : Theme.of(context).colorScheme.onSurface,
          fontSize: 21,
          fontWeight: FontWeight.w800,
        ),
      ),
    ],
  );
}
