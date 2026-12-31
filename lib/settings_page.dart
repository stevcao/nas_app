import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'app_preferences.dart';
import 'backup_network.dart';
import 'nas_api.dart';
import 'transfer_folders.dart';
import 'transfers.dart';

String _error(Object e) =>
    e is PlatformException ? e.message ?? '系统权限不可用' : showError(e);
Future<void> _guard(BuildContext context, Future<void> Function() job) async {
  try {
    await job();
  } catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(_error(e))));
    }
  }
}

class SettingsPage extends StatelessWidget {
  const SettingsPage({super.key, required this.queue});
  final Transfers queue;

  @override
  Widget build(BuildContext context) {
    final prefs = PreferencesScope.read(context);
    return ListenableBuilder(
      listenable: Listenable.merge([prefs, queue]),
      builder: (context, _) => ListView(
        key: const PageStorageKey('settings'),
        padding: const EdgeInsets.all(20),
        children: [
          Text('设置', style: Theme.of(context).textTheme.headlineMedium),
          _heading(context, '基础设置'),
          Card(
            child: Column(
              children: [
                _choice<ThemeMode>(
                  context,
                  '外观',
                  Icons.brightness_6_outlined,
                  prefs.theme,
                  {
                    ThemeMode.system: '跟随系统',
                    ThemeMode.light: '浅色',
                    ThemeMode.dark: '深色',
                  },
                  prefs.setTheme,
                ),
                _choice<bool>(
                  context,
                  '登录后打开',
                  Icons.home_outlined,
                  prefs.startWithTransfers,
                  {false: '文件', true: '传输'},
                  prefs.setStartup,
                ),
              ],
            ),
          ),
          _heading(context, '下载设置'),
          Card(
            child: Column(
              children: [
                ListTile(
                  leading: const Icon(Icons.drive_folder_upload_outlined),
                  title: const Text('默认下载目录'),
                  subtitle: Text(queue.destination?['label'] ?? '选择保存位置'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: queue.ready
                      ? () => _guard(context, () async {
                          await queue.chooseDestination();
                        })
                      : null,
                ),
                _choice<int>(
                  context,
                  '同时下载文件数',
                  Icons.downloading,
                  queue.downloadLimit,
                  {for (var i = 1; i <= 4; i++) i: '$i'},
                  queue.ready ? queue.setDownloadLimit : null,
                ),
              ],
            ),
          ),
          _heading(context, '备份设置'),
          if (queue.notice != null) Text(queue.notice!),
          Card(
            child: Column(
              children: [
                ListTile(
                  leading: const Icon(Icons.create_new_folder_outlined),
                  title: const Text('添加备份目录'),
                  subtitle: const Text('选择本地目录、NAS 目标和自动备份网络'),
                  trailing: const Icon(Icons.add),
                  onTap: queue.ready
                      ? () => editBackupRule(context, queue)
                      : null,
                ),
                for (final rule in queue.rules)
                  ListTile(
                    leading: Switch(
                      value: rule['enabled'] == true,
                      onChanged: (_) =>
                          _guard(context, () => queue.toggleRule(rule)),
                    ),
                    title: Text(rule['source']['label']),
                    subtitle: Text(
                      '备份至 ${rule['remote']}\n${policyOf(rule).label} · ${rule['enabled'] != true
                          ? '已停用'
                          : !queue.allows(rule)
                          ? '等待可用连接'
                          : '已启用'}${rule['error'] == null ? '' : '\n${rule['error']}'}',
                    ),
                    trailing: IconButton(
                      tooltip: '编辑备份项',
                      icon: const Icon(Icons.edit_outlined),
                      onPressed: () =>
                          editBackupRule(context, queue, rule: rule),
                    ),
                  ),
              ],
            ),
          ),
          if (queue.rules.isNotEmpty)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                icon: const Icon(Icons.sync),
                label: const Text('立即扫描'),
                onPressed: () => _guard(context, queue.scan),
              ),
            ),
        ],
      ),
    );
  }

  Widget _heading(BuildContext context, String title) => Padding(
    padding: const EdgeInsets.fromLTRB(4, 20, 4, 4),
    child: Text(title, style: Theme.of(context).textTheme.titleMedium),
  );
  Widget _choice<T>(
    BuildContext context,
    String title,
    IconData icon,
    T value,
    Map<T, String> choices,
    Future<void> Function(T)? select,
  ) => ListTile(
    leading: Icon(icon),
    title: Text(title),
    trailing: DropdownButton<T>(
      value: value,
      items: [
        for (final e in choices.entries)
          DropdownMenuItem(value: e.key, child: Text(e.value)),
      ],
      onChanged: select == null
          ? null
          : (v) {
              if (v != null) _guard(context, () => select(v));
            },
    ),
  );
}

Future<void> editBackupRule(
  BuildContext context,
  Transfers queue, {
  Json? rule,
  String? initialParent,
  String? initialLabel,
}) async {
  await Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => _RuleEditor(
        queue: queue,
        rule: rule,
        parent: initialParent,
        label: initialLabel,
      ),
    ),
  );
}

class _RuleEditor extends StatefulWidget {
  const _RuleEditor({required this.queue, this.rule, this.parent, this.label});
  final Transfers queue;
  final Json? rule;
  final String? parent, label;
  @override
  State<_RuleEditor> createState() => _RuleEditorState();
}

class _RuleEditorState extends State<_RuleEditor> {
  late Json? source = widget.rule?['source'];
  late String? parent = widget.rule?['parent'] ?? widget.parent;
  late String? remote = widget.rule?['remote'] ?? widget.label;
  late BackupNetwork policy = widget.rule == null
      ? widget.queue.defaultNetwork
      : policyOf(widget.rule!);
  bool busy = false;
  String? error;

  Future<void> act(Future<void> Function() job) async {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      await job();
    } catch (e) {
      if (mounted) setState(() => error = _error(e));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> remove() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('移除备份项？'),
        content: const Text('待传任务将停止。已备份到 NAS 的文件会保留。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('移除'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted || widget.queue.closed) return;
    await widget.queue.removeRule(widget.rule!);
    if (mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(widget.rule == null ? '添加备份项' : '编辑备份项')),
    body: ListView(
      padding: const EdgeInsets.all(20),
      children: [
        Card(
          child: Column(
            children: [
              ListTile(
                title: const Text('本地备份目录'),
                subtitle: Text(source?['label'] ?? '选择目录'),
                trailing: const Icon(Icons.folder_open),
                onTap: busy
                    ? null
                    : () => act(() async {
                        final picked = await widget.queue.folders.choose();
                        if (mounted && picked != null) {
                          setState(() => source = picked);
                        }
                      }),
              ),
              ListTile(
                title: const Text('NAS 目标目录'),
                subtitle: Text(remote ?? '选择可写目录'),
                trailing: const Icon(Icons.chevron_right),
                onTap: busy
                    ? null
                    : () => act(() async {
                        final picked = await Navigator.push<(String, String)>(
                          context,
                          MaterialPageRoute(
                            builder: (_) =>
                                _RemotePicker(api: widget.queue.api),
                          ),
                        );
                        if (mounted && picked != null) {
                          setState(() {
                            parent = picked.$1;
                            remote = picked.$2;
                          });
                        }
                      }),
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        Text('自动备份网络', style: Theme.of(context).textTheme.titleMedium),
        Card(
          child: Column(
            children: [
              for (final mode in BackupNetwork.values)
                ListTile(
                  title: Text(mode.label),
                  selected: mode == policy,
                  trailing: Icon(
                    mode == policy
                        ? Icons.radio_button_checked
                        : Icons.radio_button_off,
                  ),
                  onTap: busy ? null : () => setState(() => policy = mode),
                ),
            ],
          ),
        ),
        if (error != null)
          Text(
            error!,
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        const SizedBox(height: 16),
        FilledButton(
          onPressed: busy || source == null || parent == null
              ? null
              : () => act(() async {
                  await widget.queue.saveRule(
                    previous: widget.rule,
                    source: source!,
                    parent: parent!,
                    remote: remote!,
                    network: policy,
                  );
                  if (context.mounted) Navigator.pop(context);
                }),
          child: const Text('保存'),
        ),
        if (widget.rule != null)
          TextButton(
            onPressed: busy ? null : () => act(remove),
            child: const Text('移除备份项'),
          ),
      ],
    ),
  );
}

class _RemotePicker extends StatefulWidget {
  const _RemotePicker({required this.api});
  final NasApi api;
  @override
  State<_RemotePicker> createState() => _RemotePickerState();
}

class _RemotePickerState extends State<_RemotePicker> {
  final path = <NasEntry>[], entries = <NasEntry>[];
  bool shared = false, writable = false, loading = true;
  String? cursor, error;
  int revision = 0;
  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load({bool more = false}) async {
    final generation = ++revision;
    final folder = path.lastOrNull?.id;
    setState(() {
      loading = true;
      error = null;
      if (!more) {
        entries.clear();
        cursor = null;
        writable = false;
      }
    });
    try {
      final page = await widget.api.list(folder, shared, more ? cursor : null);
      final allowed = more
          ? writable
          : folder != null && await widget.api.writable(folder);
      if (!mounted || generation != revision) return;
      setState(() {
        writable = allowed;
        cursor = page.cursor;
        entries.addAll(page.items.where((e) => e.directory));
      });
    } catch (e) {
      if (mounted && generation == revision) setState(() => error = _error(e));
    } finally {
      if (mounted && generation == revision) setState(() => loading = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('选择 NAS 目录')),
    body: SafeArea(
      child: Column(
        children: [
          if (path.isEmpty)
            SegmentedButton<bool>(
              segments: const [
                ButtonSegment(value: false, label: Text('空间')),
                ButtonSegment(value: true, label: Text('共享给我')),
              ],
              selected: {shared},
              onSelectionChanged: (s) {
                shared = s.single;
                load();
              },
            )
          else
            ListTile(
              leading: const Icon(Icons.arrow_upward),
              title: Text(path.map((e) => e.name).join(' / ')),
              subtitle: Text(
                writable
                    ? '可用作备份目标'
                    : loading
                    ? '正在检查权限'
                    : '当前目录只读',
              ),
              onTap: () {
                path.removeLast();
                load();
              },
            ),
          if (loading) const LinearProgressIndicator(),
          if (error != null)
            ListTile(
              title: Text(error!),
              trailing: TextButton(
                onPressed: () => load(),
                child: const Text('重试'),
              ),
            ),
          Expanded(
            child: ListView(
              children: [
                for (final e in entries)
                  ListTile(
                    leading: const Icon(Icons.folder_outlined),
                    title: Text(e.name),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: e.access == 'offline'
                        ? null
                        : () {
                            path.add(e);
                            load();
                          },
                  ),
                if (cursor != null)
                  TextButton(
                    onPressed: loading ? null : () => load(more: true),
                    child: const Text('加载更多'),
                  ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(12),
            child: FilledButton(
              onPressed: !writable || loading || path.isEmpty
                  ? null
                  : () => Navigator.pop(context, (
                      path.last.id,
                      [
                        if (shared) '共享给我',
                        ...path.map((e) => e.name),
                      ].join('/'),
                    )),
              child: const Text('使用当前目录'),
            ),
          ),
        ],
      ),
    ),
  );
}
