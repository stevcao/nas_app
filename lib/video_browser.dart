import 'dart:async';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:window_manager/window_manager.dart';

import 'nas_api.dart';
import 'video_stream.dart';

class VideoBrowser extends StatefulWidget {
  const VideoBrowser({super.key, required this.api, required this.item});
  final NasApi api;
  final NasEntry item;

  @override
  State<VideoBrowser> createState() => _VideoBrowserState();
}

class _VideoBrowserState extends State<VideoBrowser> with WindowListener {
  final _attempt = ValueNotifier(0);
  bool _fullscreen = false;
  bool _changing = false;
  bool _ownsWindowFullscreen = false;
  bool _listeningToWindow = false;
  bool get _desktop =>
      defaultTargetPlatform == TargetPlatform.macOS ||
      defaultTargetPlatform == TargetPlatform.windows;

  Future<void> _nativeFullscreen(bool enabled) async {
    if (_desktop) {
      await windowManager.ensureInitialized();
      if (enabled && mounted && !_listeningToWindow) {
        windowManager.addListener(this);
        _listeningToWindow = true;
      }
      if (enabled && !await windowManager.isFullScreen()) {
        await windowManager.setFullScreen(true);
        _ownsWindowFullscreen = true;
      } else if (!enabled && _ownsWindowFullscreen) {
        await windowManager.setFullScreen(false);
        _ownsWindowFullscreen = false;
      }
    } else if (enabled) {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    } else {
      await SystemChrome.setPreferredOrientations([]);
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }
  }

  @override
  void onWindowLeaveFullScreen() {
    _ownsWindowFullscreen = false;
    if (mounted && _fullscreen && !_changing) {
      setState(() => _fullscreen = false);
    }
  }

  Future<void> _toggleFullscreen() async {
    if (_changing) return;
    _changing = true;
    final enabled = !_fullscreen;
    try {
      await _nativeFullscreen(enabled);
      if (!mounted) {
        if (enabled) await _nativeFullscreen(false);
        return;
      }
      setState(() => _fullscreen = enabled);
    } on Exception {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('设备暂时无法切换全屏。')));
        setState(() => _fullscreen = enabled);
      }
    } finally {
      _changing = false;
    }
  }

  @override
  void dispose() {
    if (_listeningToWindow) windowManager.removeListener(this);
    if (_fullscreen && !_changing) {
      unawaited(_nativeFullscreen(false).catchError((Object _) {}));
    }
    _attempt.dispose();
    super.dispose();
  }

  void _back() {
    if (_fullscreen) {
      unawaited(_toggleFullscreen());
    } else {
      Navigator.of(context).maybePop();
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_fullscreen,
    onPopInvokedWithResult: (popped, _) {
      if (!popped && _fullscreen) unawaited(_toggleFullscreen());
    },
    child: Scaffold(
      backgroundColor: Colors.black,
      appBar: _fullscreen
          ? null
          : AppBar(
              title: Text(widget.item.name, overflow: TextOverflow.ellipsis),
              backgroundColor: Colors.black,
              foregroundColor: Colors.white,
            ),
      body: ValueListenableBuilder<int>(
        valueListenable: _attempt,
        builder: (context, attempt, _) => _Playback(
          key: ValueKey(attempt),
          api: widget.api,
          item: widget.item,
          fullscreen: _fullscreen,
          toggleFullscreen: _toggleFullscreen,
          back: _back,
          retry: () => _attempt.value++,
        ),
      ),
    ),
  );
}

class _Playback extends StatefulWidget {
  const _Playback({
    super.key,
    required this.api,
    required this.item,
    required this.fullscreen,
    required this.toggleFullscreen,
    required this.back,
    required this.retry,
  });

  final NasApi api;
  final NasEntry item;
  final bool fullscreen;
  final VoidCallback toggleFullscreen;
  final VoidCallback back;
  final VoidCallback retry;

  @override
  State<_Playback> createState() => _PlaybackState();
}

class _PlaybackState extends State<_Playback> {
  Player? _player;
  VideoController? _controller;
  VideoStream? _source;
  final _subscriptions = <StreamSubscription<dynamic>>[];
  StreamSubscription<NasException>? _sourceErrors;
  Timer? _startup;
  bool _switching = false;
  bool _usingProxy = false;
  bool _ready = false;
  NasException? _sourceError;
  String? _error;
  double? _dragPosition;

  @override
  void initState() {
    super.initState();
    unawaited(_initialize());
  }

  Future<void> _initialize() async {
    try {
      MediaKit.ensureInitialized();
      final player = _player = Player(
        configuration: const PlayerConfiguration(
          protocolWhitelist: ['http', 'tcp'],
        ),
      );
      _controller = VideoController(player);
      _subscriptions.addAll([
        player.stream.width.listen((width) {
          if (!mounted || _switching || (width ?? 0) <= 0) return;
          _startup?.cancel();
          if (!_ready) setState(() => _ready = true);
        }),
        player.stream.error.listen((_) {
          if (!_switching) unawaited(_failed());
        }),
      ]);
      await _open(proxy: false);
    } catch (_) {
      if (mounted && _player == null) {
        setState(() => _error = '此设备无法启动视频播放器。');
      } else {
        await _failed();
      }
    }
  }

  Future<void> _open({
    required bool proxy,
    Duration position = Duration.zero,
  }) async {
    final oldSource = _source;
    _source = null;
    _sourceError = null;
    await _sourceErrors?.cancel();
    await oldSource?.close();
    if (!mounted) return;
    final source = await VideoStream.start(
      widget.api,
      widget.item,
      proxy: proxy,
    );
    if (!mounted) {
      await source.close();
      return;
    }
    _source = source;
    _sourceErrors = source.errors.listen((error) {
      _sourceError = error;
      if (!_switching && (error.status == 401 || error.status == 403)) {
        unawaited(_failed());
      }
    });
    _switching = false;
    _startup = Timer(const Duration(seconds: 22), () {
      if (!_ready) unawaited(_failed());
    });
    await _player!.open(Media(source.uri.toString(), start: position));
  }

  Future<void> _failed() async {
    if (!mounted || _switching || _error != null) return;
    _switching = true;
    _startup?.cancel();
    final error = _sourceError;
    final status = error?.status;
    if (!_usingProxy && status != 401 && status != 403 && status != 410) {
      setState(() {
        _usingProxy = true;
        _ready = false;
      });
      try {
        final position = _player!.state.position;
        await _player!.stop();
        if (!mounted) return;
        await _open(proxy: true, position: position);
        return;
      } catch (_) {
        if (!mounted) return;
      }
    }
    if (!mounted) return;
    _switching = true;
    _startup?.cancel();
    final failure = _sourceError ?? error;
    setState(() {
      _error = failure != null && failure.status != 404
          ? failure.message
          : '无法播放此视频，NAS 上也没有可用的兼容预览。';
    });
    final source = _source;
    _source = null;
    await source?.close();
  }

  @override
  void dispose() {
    _startup?.cancel();
    for (final sub in _subscriptions) {
      unawaited(sub.cancel());
    }
    if (_sourceErrors case final sub?) unawaited(sub.cancel());
    if (_source case final source?) unawaited(source.close());
    if (_player case final player?) unawaited(player.dispose());
    super.dispose();
  }

  void _seek(Player player, Duration position) {
    final max = player.state.duration.inMilliseconds;
    if (!_ready || max <= 0) return;
    unawaited(
      player.seek(
        Duration(milliseconds: position.inMilliseconds.clamp(0, max)),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final player = _player;
    final controller = _controller;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): widget.back,
        const SingleActivator(LogicalKeyboardKey.keyF): widget.toggleFullscreen,
        if (player != null && _ready && _error == null) ...{
          const SingleActivator(LogicalKeyboardKey.space): () =>
              unawaited(player.playOrPause()),
          const SingleActivator(LogicalKeyboardKey.arrowRight): () => _seek(
            player,
            player.state.position + const Duration(seconds: 10),
          ),
          const SingleActivator(LogicalKeyboardKey.arrowLeft): () => _seek(
            player,
            player.state.position - const Duration(seconds: 10),
          ),
        },
      },
      child: Focus(
        autofocus: true,
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (controller != null)
              Video(
                controller: controller,
                controls: NoVideoControls,
                pauseUponEnteringBackgroundMode: true,
                resumeUponEnteringForegroundMode: false,
              ),
            if (_error case final error?)
              Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        error,
                        style: const TextStyle(color: Colors.white),
                        textAlign: TextAlign.center,
                      ),
                      TextButton(
                        onPressed: widget.retry,
                        child: const Text('重新播放'),
                      ),
                    ],
                  ),
                ),
              )
            else if (!_ready)
              Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const CircularProgressIndicator(),
                    if (_usingProxy)
                      const Padding(
                        padding: EdgeInsets.only(top: 12),
                        child: Text(
                          '正在尝试 NAS 兼容预览',
                          style: TextStyle(color: Colors.white),
                        ),
                      ),
                  ],
                ),
              ),
            Align(
              alignment: Alignment.bottomCenter,
              child: ColoredBox(
                color: const Color(0xBE000000),
                child: SafeArea(
                  top: false,
                  minimum: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 6,
                  ),
                  child: _controls(player),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _controls(Player? player) => Row(
    children: [
      StreamBuilder<bool>(
        stream: player?.stream.playing,
        initialData: player?.state.playing ?? false,
        builder: (context, snapshot) {
          final playing = snapshot.data ?? false;
          return _button(
            playing ? '暂停' : '播放',
            playing ? Icons.pause : Icons.play_arrow,
            _ready && _error == null && player != null
                ? () => unawaited(player.playOrPause())
                : null,
          );
        },
      ),
      Expanded(
        child: StreamBuilder<Duration>(
          stream: player?.stream.duration,
          initialData: player?.state.duration,
          builder: (context, length) => StreamBuilder<Duration>(
            stream: player?.stream.position,
            initialData: player?.state.position,
            builder: (context, current) {
              final duration = length.data ?? Duration.zero;
              final total = duration.inMilliseconds;
              final active =
                  _ready && _error == null && player != null && total > 0;
              final value =
                  (_dragPosition ??
                          current.data?.inMilliseconds.toDouble() ??
                          0)
                      .clamp(0.0, total.toDouble());
              return Row(
                children: [
                  if (MediaQuery.sizeOf(context).width >= 360)
                    Text(
                      _time(Duration(milliseconds: value.round())),
                      style: const TextStyle(color: Colors.white),
                    ),
                  Expanded(
                    child: Slider(
                      value: value,
                      max: total > 0 ? total.toDouble() : 1,
                      label: _time(Duration(milliseconds: value.round())),
                      semanticFormatterCallback: (value) =>
                          _time(Duration(milliseconds: value.round())),
                      onChanged: active
                          ? (value) => setState(() => _dragPosition = value)
                          : null,
                      onChangeEnd: active
                          ? (value) {
                              _seek(
                                player,
                                Duration(milliseconds: value.round()),
                              );
                              setState(() => _dragPosition = null);
                            }
                          : null,
                    ),
                  ),
                  Text(
                    _time(duration),
                    style: const TextStyle(color: Colors.white),
                  ),
                ],
              );
            },
          ),
        ),
      ),
      _button(
        widget.fullscreen ? '退出全屏' : '全屏',
        widget.fullscreen ? Icons.fullscreen_exit : Icons.fullscreen,
        widget.toggleFullscreen,
      ),
    ],
  );

  Widget _button(String label, IconData icon, VoidCallback? action) =>
      IconButton(
        onPressed: action,
        tooltip: label,
        icon: Icon(icon),
        color: Colors.white,
        disabledColor: Colors.white38,
      );
}

String _time(Duration duration) {
  final hours = duration.inHours;
  final minutes = (duration.inMinutes % 60).toString().padLeft(2, '0');
  final seconds = (duration.inSeconds % 60).toString().padLeft(2, '0');
  return hours == 0 ? '$minutes:$seconds' : '$hours:$minutes:$seconds';
}
