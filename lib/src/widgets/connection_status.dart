import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../security/seed_vault.dart';

class DeviceConnections extends StatefulWidget {
  const DeviceConnections({super.key, required this.builder});

  final Widget Function(BuildContext context, bool? airplane, bool? online, bool? wifi) builder;

  @override
  State<DeviceConnections> createState() => _DeviceConnectionsState();
}

class _DeviceConnectionsState extends State<DeviceConnections> {
  ({bool airplane, bool online, bool wifi})? _status;
  Timer? _timer;
  bool _pending = false;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => _refresh());
  }

  Future<void> _refresh() async {
    if (_pending || WidgetsBinding.instance.lifecycleState == AppLifecycleState.paused) {
      return;
    }
    _pending = true;
    try {
      final status = await const SeedVault().connections();
      if (mounted && status != _status) {
        setState(() => _status = status);
      }
    } on MissingPluginException {
      _timer?.cancel();
    } on VaultReplyTimeout {
      if (mounted && _status != null) setState(() => _status = null);
    } on PlatformException {
      if (mounted && _status != null) setState(() => _status = null);
    } finally {
      _pending = false;
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      widget.builder(context, _status?.airplane, _status?.online, _status?.wifi);
}

class OpenQuickSettings extends StatelessWidget {
  const OpenQuickSettings({super.key, this.filled = false});

  final bool filled;

  Future<void> _open(BuildContext context) async {
    try {
      await const SeedVault().openQuickSettings();
    } catch (error) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(vaultErrorMessage(error))));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    const label = Text('Open quick settings');
    if (!filled) {
      return TextButton(onPressed: () => _open(context), child: label);
    }
    return FilledButton(
      onPressed: () => _open(context),
      style: FilledButton.styleFrom(
        minimumSize: const Size(0, 44),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        textStyle: const TextStyle(fontFamily: 'Geist', fontSize: 14, fontWeight: FontWeight.w500),
      ),
      child: label,
    );
  }
}
