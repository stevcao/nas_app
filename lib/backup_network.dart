import 'dart:async';
import 'package:connectivity_plus/connectivity_plus.dart';

enum LinkType { wifi, ethernet, other }

enum BackupNetwork {
  wifi('仅 Wi-Fi'),
  lan('Wi-Fi 或有线网络'),
  any('任意可用网络');

  const BackupNetwork(this.label);
  final String label;
  bool allows(Set<LinkType> links) => switch (this) {
    BackupNetwork.wifi => links.contains(LinkType.wifi),
    BackupNetwork.lan =>
      links.contains(LinkType.wifi) || links.contains(LinkType.ethernet),
    BackupNetwork.any => links.isNotEmpty,
  };
}

BackupNetwork policyOf(Map<String, dynamic> rule) =>
    BackupNetwork.values
        .where((mode) => mode.name == rule['network'])
        .firstOrNull ??
    BackupNetwork.any;

class BackupNetworkMonitor {
  BackupNetworkMonitor(this.changed);
  final void Function(Set<LinkType>) changed;
  StreamSubscription<List<ConnectivityResult>>? _events;
  int _revision = 0;
  void start() {
    _events = Connectivity().onConnectivityChanged.listen(
      (values) {
        _revision++;
        _update(values);
      },
      onError: (Object _) {
        _revision++;
        changed({});
      },
    );
    unawaited(refresh());
  }

  Future<void> refresh() async {
    final revision = ++_revision;
    try {
      final values = await Connectivity().checkConnectivity();
      if (revision == _revision) _update(values);
    } catch (_) {
      if (revision == _revision) changed({});
    }
  }

  void _update(List<ConnectivityResult> values) => changed({
    for (final v in values)
      if (v != ConnectivityResult.none)
        switch (v) {
          ConnectivityResult.wifi => LinkType.wifi,
          ConnectivityResult.ethernet => LinkType.ethernet,
          _ => LinkType.other,
        },
  });
  void dispose() {
    _revision++;
    unawaited(_events?.cancel());
  }
}
