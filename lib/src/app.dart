import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import 'security/seed_vault.dart';
import 'security/vault_gate.dart';
import 'theme/signer_theme.dart';

class SignerApp extends StatefulWidget {
  const SignerApp({super.key});

  @override
  State<SignerApp> createState() => _SignerAppState();
}

class _SignerAppState extends State<SignerApp> {
  ThemeMode _mode = ThemeMode.system;
  bool _changed = false;

  @override
  void initState() {
    super.initState();
    _loadAppearance();
  }

  Future<void> _loadAppearance() async {
    try {
      final name = await const SeedVault().appearance();
      if (mounted && !_changed) {
        setState(() => _mode = ThemeMode.values.byName(name));
      }
    } on MissingPluginException {
      // The system appearance is also the default without the Android channel.
    } on VaultReplyTimeout {
      return;
    } on PlatformException {
      // A failed preference read leaves the system appearance in effect.
    }
  }

  Future<void> _setAppearance(ThemeMode mode) async {
    await const SeedVault().setAppearance(mode.name);
    if (mounted) {
      setState(() {
        _changed = true;
        _mode = mode;
      });
    }
  }

  @override
  Widget build(BuildContext context) => SignerAppearance(
    mode: _mode,
    onChanged: _setAppearance,
    child: MaterialApp(
      title: 'Zigner',
      builder: (context, child) => PrivacyShield(child: child ?? const SizedBox.shrink()),
      theme: ZignerTheme.build(Brightness.light),
      darkTheme: ZignerTheme.build(Brightness.dark),
      themeMode: _mode,
      home: const VaultGate(),
    ),
  );
}
