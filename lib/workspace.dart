import 'dart:async';

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import 'image_browser.dart';
import 'live_connection.dart';
import 'main.dart' show NasMark, navy, teal;
import 'media_kind.dart';
import 'nas_api.dart';
import 'video_browser.dart';
import 'transfers.dart';
import 'transfer_page.dart';
import 'settings_page.dart';
import 'backup_network.dart';
import 'app_preferences.dart';
import 'package:flutter/services.dart';

class NasWorkspace extends StatefulWidget {
  const NasWorkspace({super.key, required this.api, required this.onExit});
  final NasApi api;
  final ValueChanged<String?> onExit;

  @override
  State<NasWorkspace> createState() => _NasWorkspaceState();
}

class _NasWorkspaceState extends State<NasWorkspace>
    with WidgetsBindingObserver {
  NasApi get api => widget.api;
  late final LiveConnection _live;
  ConnectionStateNas _status = ConnectionStateNas.connecting;
  int _tab = 0;
  late final BackupNetworkMonitor _network;
  bool _directoryWritable = false;
  int _revision = 0;
  int _identityRevision = 0;
  bool _shared = false;
  bool _loading = false;
  bool _identityBusy = false;
  bool _exiting = false;
  late final Transfers _queue;
  bool _selecting = false;
  bool? _wechat;
  String? _listError;
  String? _identityError;
  String? _cursor;
  final _path = <NasEntry>[];
  final _entries = <NasEntry>[];
  MaterialPageRoute<void>? _previewRoute;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _tab = PreferencesScope.read(context).startWithTransfers ? 2 : 0;
    _queue = Transfers(
      api.transferSession(),
      refresh: () {
        if (mounted && !_exiting && !_loading) unawaited(_load());
      },
    );
    _queue.setReachable(false);
    _network = BackupNetworkMonitor(_queue.networkChanged)..start();
    unawaited(_queue.initialize());
    _live = LiveConnection(
      open: api.liveSocket,
      onState: (status) {
        if (!mounted || _exiting) return;
        setState(() => _status = status);
        _queue.setReachable(status == ConnectionStateNas.online);
        if (status == ConnectionStateNas.online && !_loading) {
          unawaited(_load());
        }
      },
      onExpired: _expired,
    );
    unawaited(_load());
    _live.start();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_exiting) return;
    if (state == AppLifecycleState.resumed) {
      _queue.networkChanged({});
      unawaited(_network.refresh());
      _queue.foreground(true);
      _live.start();
      if (_tab == 1) unawaited(_refreshIdentity());
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      _queue.foreground(false);
      _live.pause();
    }
  }

  void _expired() {
    if (!mounted || _exiting) return;
    _exiting = true;
    _queue.foreground(false);
    _live.dispose();
    final preview = _previewRoute;
    if (preview != null && preview.isActive) {
      Navigator.of(context).removeRoute(preview);
    }
    Navigator.of(context).popUntil((route) => route.isFirst);
    widget.onExit('会话已过期，请重新登录。');
  }

  Future<void> _preview(NasEntry entry, NasMediaKind kind) async {
    if (_previewRoute != null || _exiting) return;
    final folder = _path.lastOrNull?.id;
    final shared = _shared;
    final cursor = _cursor;
    final images = _entries
        .where(
          (item) =>
              item.access != 'offline' && mediaKind(item) == NasMediaKind.image,
        )
        .toList();
    final route = MaterialPageRoute<void>(
      builder: (_) => kind == NasMediaKind.image
          ? ImageBrowser(
              api: api,
              images: images,
              initial: images.indexWhere((image) => image.id == entry.id),
              nextCursor: cursor,
              listNext: (cursor) => api.list(folder, shared, cursor),
            )
          : VideoBrowser(api: api, item: entry),
    );
    _previewRoute = route;
    await Navigator.of(context).push(route);
    _previewRoute = null;
  }

  Future<void> _load({bool next = false}) async {
    if (_exiting || (next && (_loading || _cursor == null))) return;
    final revision = ++_revision;
    setState(() {
      _loading = true;
      _listError = null;
    });
    try {
      final folder = _path.lastOrNull?.id;
      final page = await api.list(
        _path.lastOrNull?.id,
        _shared,
        next ? _cursor : null,
      );
      if (!mounted || revision != _revision || _exiting) return;
      setState(() {
        if (!next) _entries.clear();
        _entries.addAll(page.items);
        _cursor = page.cursor;
      });
      if (!next && folder != null) {
        bool writable = false;
        try {
          writable = await api.writable(folder);
        } on Exception {
          /* Read access is independent. */
        }
        if (mounted && revision == _revision && !_exiting) {
          setState(() => _directoryWritable = writable);
        }
      }
    } catch (error) {
      if (!mounted || revision != _revision || _exiting) return;
      if (error is NasException && error.status == 401) {
        _expired();
      } else {
        setState(() => _listError = showError(error));
      }
    } finally {
      if (mounted && revision == _revision && !_exiting) {
        setState(() => _loading = false);
      }
    }
  }

  void _navigate(VoidCallback change) {
    setState(() {
      change();
      _directoryWritable = false;
      _entries.clear();
      _cursor = null;
    });
    unawaited(_load());
  }

  void _select(int tab) {
    setState(() => _tab = tab);
    if (tab == 1) unawaited(_refreshIdentity());
  }

  Future<void> _refreshIdentity() async {
    final revision = ++_identityRevision;
    setState(() {
      _identityBusy = true;
      _identityError = null;
    });
    try {
      final linked = await api.wechatLinked();
      if (mounted && revision == _identityRevision) {
        setState(() => _wechat = linked);
      }
    } catch (error) {
      if (!mounted || revision != _identityRevision) return;
      if (error is NasException && error.status == 401) {
        _expired();
      } else {
        setState(() => _identityError = showError(error));
      }
    } finally {
      if (mounted && revision == _identityRevision) {
        setState(() => _identityBusy = false);
      }
    }
  }

  Future<void> _bind() async {
    setState(() {
      _identityBusy = true;
      _identityError = null;
    });
    try {
      final url = await api.wechatAuthorization();
      if (!mounted || _exiting) return;
      if (!await launchUrl(url, mode: LaunchMode.externalApplication)) {
        throw const NasException('无法打开系统浏览器。');
      }
      if (mounted) _message('请在浏览器完成微信授权，返回后可刷新绑定状态。');
    } catch (error) {
      if (!mounted) return;
      if (error is NasException && error.status == 401) {
        _expired();
      } else {
        setState(() => _identityError = showError(error));
      }
    } finally {
      if (mounted) setState(() => _identityBusy = false);
    }
  }

  Future<void> _logout() async {
    setState(() => _exiting = true);
    _queue.foreground(false);
    String? notice;
    try {
      await api.signOut();
    } catch (error) {
      if (error is! NasException || error.status != 401) {
        notice = '已在本机退出，NAS 暂未确认会话撤销。';
      }
    }
    if (!mounted) return;
    _live.dispose();
    widget.onExit(notice);
  }

  void _message(String message) => ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));

  Future<void> _transfer(
    Future<void> Function() action, {
    bool showQueue = true,
  }) async {
    if (_selecting || _exiting) return;
    if (!_queue.ready) {
      _message(_queue.notice ?? '传输队列正在加载。');
      return;
    }
    setState(() => _selecting = true);
    try {
      await action();
      if (mounted && !_exiting && showQueue) _select(2);
    } catch (error) {
      if (mounted) {
        _message(
          error is PlatformException
              ? error.message ?? '无法访问目录'
              : showError(error),
        );
      }
    } finally {
      if (mounted) setState(() => _selecting = false);
    }
  }

  Future<void> _download(NasEntry item) => _transfer(
    () => _queue.enqueueDownload(item, [
      if (_shared) '共享给我',
      ..._path.map((e) => e.name),
      item.name,
    ]),
  );

  @override
  void dispose() {
    _network.dispose();
    _queue.dispose();
    WidgetsBinding.instance.removeObserver(this);
    _live.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: _tab == 0 && _path.isEmpty,
    onPopInvokedWithResult: (popped, _) {
      if (popped) return;
      if (_tab != 0) {
        _select(0);
      } else if (_path.isNotEmpty) {
        _navigate(_path.removeLast);
      }
    },
    child: LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= 780;
        final area = _tab == 0
            ? _files()
            : _tab == 1
            ? _account()
            : _tab == 2
            ? TransferPage(queue: _queue)
            : SettingsPage(queue: _queue);
        return Scaffold(
          appBar: wide
              ? null
              : AppBar(
                  title: const NasMark(),
                  actions: [
                    Padding(
                      padding: const EdgeInsets.only(right: 12),
                      child: _connection(),
                    ),
                  ],
                ),
          bottomNavigationBar: wide
              ? null
              : NavigationBar(
                  selectedIndex: _tab,
                  onDestinationSelected: _select,
                  destinations: const [
                    NavigationDestination(
                      icon: Icon(Icons.folder_outlined),
                      selectedIcon: Icon(Icons.folder),
                      label: '文件',
                    ),
                    NavigationDestination(
                      icon: Icon(Icons.person_outline),
                      selectedIcon: Icon(Icons.person),
                      label: '账号',
                    ),
                    NavigationDestination(
                      icon: Icon(Icons.swap_vert),
                      label: '传输',
                    ),
                    NavigationDestination(
                      icon: Icon(Icons.settings_outlined),
                      label: '设置',
                    ),
                  ],
                ),
          body: SafeArea(
            child: wide
                ? Row(
                    children: [
                      _sidebar(),
                      Expanded(
                        child: Column(
                          children: [
                            Container(
                              color: Theme.of(context).colorScheme.surface,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 26,
                                vertical: 10,
                              ),
                              child: Row(
                                children: [
                                  const Icon(Icons.lan_outlined, size: 18),
                                  const SizedBox(width: 9),
                                  Expanded(
                                    child: Text(
                                      api.server.host,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                  _connection(),
                                ],
                              ),
                            ),
                            Expanded(child: area),
                          ],
                        ),
                      ),
                    ],
                  )
                : area,
          ),
        );
      },
    ),
  );

  Widget _connection() {
    final (label, color) = switch (_status) {
      ConnectionStateNas.online => (
        '已连接',
        Theme.of(context).colorScheme.primary,
      ),
      ConnectionStateNas.connecting => (
        '连接中',
        Theme.of(context).colorScheme.onSurface,
      ),
      ConnectionStateNas.retrying => ('重连中', const Color(0xFF935510)),
      ConnectionStateNas.paused => (
        '已暂停',
        Theme.of(context).colorScheme.onSurface,
      ),
    };
    return ActionChip(
      avatar: Icon(Icons.circle, color: color, size: 10),
      label: Text(
        label,
        style: TextStyle(color: color, fontWeight: FontWeight.w600),
      ),
      backgroundColor: Theme.of(context).colorScheme.surfaceContainer,
      tooltip: '重新连接 NAS',
      onPressed: _exiting ? null : _live.start,
    );
  }

  Widget _sidebar() => Container(
    width: 222,
    color: navy,
    padding: const EdgeInsets.fromLTRB(18, 24, 18, 20),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const NasMark(dark: true),
        const SizedBox(height: 34),
        for (final (index, label, icon) in [
          (0, '文件', Icons.folder_outlined),
          (1, '账号', Icons.person_outline),
          (2, '传输', Icons.swap_vert),
          (3, '设置', Icons.settings_outlined),
        ])
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: ListTile(
              selected: _tab == index,
              selectedTileColor: const Color(0xFF264354),
              selectedColor: Colors.white,
              textColor: const Color(0xFFC3D8DC),
              iconColor: const Color(0xFFC3D8DC),
              leading: Icon(icon),
              title: Text(label),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
              ),
              onTap: () => _select(index),
            ),
          ),
        const Spacer(),
        Text(
          api.account!.name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(color: Colors.white),
        ),
        Text(
          api.account!.username,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(color: Color(0xFFC3D8DC)),
        ),
      ],
    ),
  );

  Widget _files() {
    final title = _path.lastOrNull?.name ?? '文件';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  if (_path.isNotEmpty)
                    IconButton(
                      tooltip: '返回上一级',
                      onPressed: () => _navigate(_path.removeLast),
                      icon: const Icon(Icons.arrow_back),
                    ),
                  Expanded(
                    child: Text(
                      title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: _heading(context),
                    ),
                  ),
                  if (_path.isNotEmpty && _directoryWritable)
                    PopupMenuButton<String>(
                      tooltip: '上传',
                      icon: const Icon(Icons.upload_outlined),
                      onSelected: (action) {
                        final parent = _path.last.id;
                        final label = _path.map((e) => e.name).join('/');
                        unawaited(
                          _transfer(
                            () => action == 'files'
                                ? _queue.addFiles(parent)
                                : editBackupRule(
                                    context,
                                    _queue,
                                    initialParent: parent,
                                    initialLabel: label,
                                  ),
                          ),
                        );
                      },
                      itemBuilder: (_) => const [
                        PopupMenuItem(value: 'files', child: Text('上传文件')),
                        PopupMenuItem(value: 'auto', child: Text('添加自动上传目录')),
                      ],
                    ),
                  IconButton(
                    tooltip: '刷新目录',
                    onPressed: _loading ? null : _load,
                    icon: const Icon(Icons.refresh),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              if (_path.isEmpty)
                SegmentedButton<bool>(
                  segments: const [
                    ButtonSegment(
                      value: false,
                      label: Text('空间'),
                      icon: Icon(Icons.storage_outlined),
                    ),
                    ButtonSegment(
                      value: true,
                      label: Text('共享给我'),
                      icon: Icon(Icons.group_outlined),
                    ),
                  ],
                  selected: {_shared},
                  onSelectionChanged: (value) {
                    if (value.single != _shared) {
                      _navigate(() => _shared = value.single);
                    }
                  },
                )
              else
                SingleChildScrollView(
                  reverse: true,
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      TextButton(
                        onPressed: () => _navigate(_path.clear),
                        child: Text(_shared ? '共享给我' : '空间'),
                      ),
                      for (var i = 0; i < _path.length; i++) ...[
                        const Icon(Icons.chevron_right, size: 17),
                        if (i == _path.length - 1)
                          Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            child: Text(_path[i].name),
                          )
                        else
                          TextButton(
                            onPressed: () => _navigate(
                              () => _path.removeRange(i + 1, _path.length),
                            ),
                            child: Text(_path[i].name),
                          ),
                      ],
                    ],
                  ),
                ),
            ],
          ),
        ),
        if (_loading) const LinearProgressIndicator(),
        if (_listError case final error?)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    error,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
                TextButton(
                  onPressed: _loading ? null : _load,
                  child: const Text('重试'),
                ),
              ],
            ),
          ),
        Expanded(
          child: RefreshIndicator(
            onRefresh: _load,
            child: ListView.builder(
              key: ValueKey((_shared, _path.lastOrNull?.id)),
              physics: const AlwaysScrollableScrollPhysics(),
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
              itemCount: _entries.length + 1,
              itemBuilder: (context, index) {
                if (index < _entries.length) return _entry(_entries[index]);
                if (_cursor != null) {
                  return Center(
                    child: TextButton(
                      onPressed: _loading ? null : () => _load(next: true),
                      child: const Text('加载更多'),
                    ),
                  );
                }
                if (_entries.isEmpty && !_loading && _listError == null) {
                  return Padding(
                    padding: const EdgeInsets.only(top: 72),
                    child: Column(
                      children: [
                        const Icon(Icons.folder_open, size: 38, color: teal),
                        const SizedBox(height: 12),
                        Text(
                          _path.isNotEmpty
                              ? '这里还没有文件'
                              : (_shared ? '还没有共享给你的文件' : '还没有可访问的空间'),
                        ),
                      ],
                    ),
                  );
                }
                return const SizedBox.shrink();
              },
            ),
          ),
        ),
      ],
    );
  }

  Widget _entry(NasEntry entry) => Builder(
    builder: (context) {
      final offline = entry.access == 'offline';
      final kind = mediaKind(entry);
      return Card(
        margin: const EdgeInsets.only(bottom: 7),
        elevation: 0,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        child: ListTile(
          enabled: !offline,
          leading: Icon(switch (kind) {
            NasMediaKind.image => Icons.image_outlined,
            NasMediaKind.video => Icons.movie_outlined,
            null =>
              entry.directory
                  ? Icons.folder_outlined
                  : Icons.insert_drive_file_outlined,
          }, color: teal),
          title: Text(entry.name, maxLines: 2, overflow: TextOverflow.ellipsis),
          subtitle: offline
              ? const Text('离线')
              : (entry.bytes == null ? null : Text(_formatBytes(entry.bytes!))),
          trailing: entry.directory
              ? const Icon(Icons.chevron_right)
              : IconButton(
                  tooltip: '下载 ${entry.name}',
                  icon: const Icon(Icons.download_outlined),
                  onPressed: offline || _selecting
                      ? null
                      : () => _download(entry),
                ),
          onTap: offline
              ? null
              : () {
                  if (entry.directory) {
                    _navigate(() => _path.add(entry));
                  } else if (kind != null) {
                    unawaited(_preview(entry, kind));
                  } else {
                    unawaited(_download(entry));
                  }
                },
        ),
      );
    },
  );

  Widget _account() => ListView(
    padding: const EdgeInsets.all(20),
    children: [
      Text('账号', style: _heading(context)),
      const SizedBox(height: 20),
      Card(
        elevation: 0,
        child: ListTile(
          leading: const CircleAvatar(child: Icon(Icons.person_outline)),
          title: Text(api.account!.name),
          subtitle: Text(api.account!.username),
        ),
      ),
      Card(
        elevation: 0,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('微信', style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: 6),
              Text(switch (_wechat) {
                true => '已绑定',
                false => '未绑定',
                null => '正在获取绑定状态',
              }),
              if (_identityBusy) const LinearProgressIndicator(),
              if (_identityError case final error?)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(
                    error,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                children: [
                  if (_wechat == false)
                    FilledButton.tonal(
                      onPressed: _identityBusy || _exiting ? null : _bind,
                      child: const Text('绑定微信'),
                    ),
                  OutlinedButton(
                    onPressed: _identityBusy || _exiting
                        ? null
                        : _refreshIdentity,
                    child: const Text('刷新状态'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
      const SizedBox(height: 12),
      Align(
        alignment: Alignment.centerLeft,
        child: OutlinedButton.icon(
          onPressed: _exiting ? null : _logout,
          icon: const Icon(Icons.logout),
          label: const Text('退出登录'),
        ),
      ),
    ],
  );
}

TextStyle? _heading(BuildContext context) => Theme.of(
  context,
).textTheme.headlineMedium?.copyWith(fontWeight: FontWeight.w800);

String _formatBytes(int size) {
  if (size < 1024) return '$size B';
  double value = size.toDouble();
  for (final unit in ['KB', 'MB', 'GB', 'TB', 'PB']) {
    value /= 1024;
    if (value < 1024 || unit == 'PB') {
      return '${value.toStringAsFixed(1)} $unit';
    }
  }
  return '$size B';
}
