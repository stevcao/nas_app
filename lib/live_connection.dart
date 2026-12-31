import 'dart:async';
import 'dart:io';
import 'dart:math';

enum ConnectionStateNas { connecting, online, retrying, paused }

class LiveConnection {
  LiveConnection({
    required this.open,
    required this.onState,
    required this.onExpired,
    this.heartbeat = const Duration(seconds: 15),
    this.deadline = const Duration(seconds: 8),
    this.retryBase = const Duration(seconds: 1),
  });

  final Future<WebSocket> Function() open;
  final void Function(ConnectionStateNas) onState;
  final void Function() onExpired;
  final Duration heartbeat;
  final Duration deadline;
  final Duration retryBase;
  WebSocket? _socket;
  StreamSubscription<dynamic>? _subscription;
  Timer? _timer;
  Timer? _watchdog;
  int _generation = 0;
  int _failures = 0;

  void start() {
    _release();
    _failures = 0;
    unawaited(_connect(_generation));
  }

  void pause() {
    _release();
    onState(ConnectionStateNas.paused);
  }

  void dispose() => _release();

  Future<void> _connect(int generation) async {
    onState(
      _failures == 0
          ? ConnectionStateNas.connecting
          : ConnectionStateNas.retrying,
    );
    try {
      final pending = open();
      final socket = await pending.timeout(
        deadline,
        onTimeout: () {
          unawaited(
            pending.then<void>((lateSocket) async {
              await lateSocket.close();
            }, onError: (Object _) {}),
          );
          throw TimeoutException('WebSocket handshake');
        },
      );
      if (generation != _generation) {
        await socket.close();
        return;
      }
      _socket = socket;
      _watchdog = Timer(deadline, () => _failed(generation));
      var ready = false;
      _subscription = socket.listen(
        (message) {
          if (generation != _generation) return;
          if (message == 'ready' && !ready) {
            ready = true;
            _watchdog?.cancel();
            _failures = 0;
            onState(ConnectionStateNas.online);
            _timer = Timer.periodic(heartbeat, (_) {
              if (generation != _generation) return;
              socket.add('ping');
              _watchdog?.cancel();
              _watchdog = Timer(deadline, () => _failed(generation));
            });
          } else if (message == 'pong' && ready) {
            _watchdog?.cancel();
          }
        },
        onError: (Object _) => _failed(generation),
        onDone: () {
          if (generation != _generation) return;
          if (socket.closeCode == 4401) {
            _release();
            onExpired();
          } else {
            _failed(generation);
          }
        },
        cancelOnError: true,
      );
    } catch (_) {
      _failed(generation);
    }
  }

  void _failed(int generation) {
    if (generation != _generation) return;
    _release();
    final multiplier = 1 << min(_failures++, 5);
    onState(ConnectionStateNas.retrying);
    final next = _generation;
    final delay = retryBase * multiplier;
    _timer = Timer(
      delay + delay * (Random().nextDouble() * 0.2),
      () => _connect(next),
    );
  }

  void _release() {
    _generation++;
    _timer?.cancel();
    _watchdog?.cancel();
    if (_subscription case final subscription?) {
      unawaited(subscription.cancel());
    }
    if (_socket case final socket?) {
      unawaited(socket.close().then<void>((_) {}, onError: (Object _) {}));
    }
    _subscription = null;
    _socket = null;
  }
}
