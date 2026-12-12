import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../security/seed_vault.dart';
import '../security/vault_route.dart';
import '../theme/signer_theme.dart';
import '../widgets/backup_quiz.dart';
import 'account_export_screen.dart';

class SettingsScreen extends StatelessWidget {
  const SettingsScreen({super.key, required this.onLock, required this.onErased});
  final VoidCallback onLock, onErased;
  @override
  Widget build(BuildContext context) => SignerPage(
    onBack: () => Navigator.pop(context),
    children: [
      const SignerCard(
        child: InfoRow(
          icon: Icons.key_outlined,
          title: 'Main account',
          detail: 'Account 0 · Zcash Testnet',
        ),
      ),
      const SizedBox(height: 24),
      _row(
        context,
        Icons.qr_code_2_rounded,
        'Show account QR',
        'Connect viewing access to Vizor',
        () =>
            Navigator.push<void>(context, VaultRoute(builder: (_) => const AccountExportScreen())),
      ),
      _row(
        context,
        Icons.fact_check_outlined,
        'Practice backup check',
        'Check three words from your paper',
        () =>
            Navigator.push<void>(context, VaultRoute(builder: (_) => const PracticeBackupScreen())),
      ),
      const Divider(height: 32),
      _row(context, Icons.lock_outline_rounded, 'Lock now', 'Close this signer session', onLock),
      const SizedBox(height: 24),
      OutlinedButton.icon(
        onPressed: () => Navigator.push<void>(
          context,
          VaultRoute(builder: (_) => EraseSignerScreen(onErased: onErased)),
        ),
        style: OutlinedButton.styleFrom(foregroundColor: SignerColors.destructive),
        icon: const Icon(Icons.delete_outline_rounded),
        label: const Text('Erase signer'),
      ),
    ],
  );
  Widget _row(
    BuildContext context,
    IconData icon,
    String title,
    String detail,
    VoidCallback action,
  ) => ListTile(
    contentPadding: const EdgeInsets.symmetric(vertical: 8),
    leading: Icon(icon, color: SignerColors.mint),
    title: Text(title, style: const TextStyle(fontSize: 15, color: SignerColors.text)),
    subtitle: Text(detail, style: const TextStyle(fontSize: 12)),
    trailing: const Icon(Icons.chevron_right_rounded, size: 20),
    onTap: action,
  );
}

/// Repairs change detection, which is always on, if its stored keys were
/// lost or damaged: one prompt decrypts the signer to derive
/// the view-only keys, a second seals them under their own hardware key.
/// Pops `true` once it is on.
class ChangeDetectionScreen extends StatefulWidget {
  const ChangeDetectionScreen({super.key});
  @override
  State<ChangeDetectionScreen> createState() => _ChangeDetectionScreenState();
}

class _ChangeDetectionScreenState extends State<ChangeDetectionScreen> {
  bool _busy = false, _done = false;

  /// The keys are derived and wait in Android: a retry only seals them, so
  /// the seed is not decrypted again.
  bool _prepared = false;
  String? _error;

  Future<void> _start() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    const vault = SeedVault();
    try {
      if (!_prepared) {
        await vault.prepareViewKeys();
        if (!mounted) {
          await vault.discardDraft();
          return;
        }
        _prepared = true;
      }
      await vault.sealViewKeys();
      if (mounted) setState(() => _done = true);
    } catch (e) {
      final cancelled = e is PlatformException && e.code == 'AUTH_CANCELLED';
      if (!(_prepared && cancelled)) {
        // Start over: Android drops pending keys on discard.
        _prepared = false;
        unawaited(vault.discardDraft().catchError((Object _) {}));
      }
      if (mounted) setState(() => _error = vaultErrorMessage(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void dispose() {
    if (_prepared && !_done) {
      unawaited(const SeedVault().discardDraft().catchError((Object _) {}));
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy,
    child: SignerPage(
      onBack: _busy ? null : () => Navigator.pop(context, _done),
      title: _done ? 'Change detection\nis on.' : 'Turn on\nchange detection.',
      description: _done
          ? 'Zigner now labels change and your own addresses when you review a request.'
          : 'Zigner will unlock your signer once to make a view-only key, then once more to lock that key away. Nothing is signed.',
      footer: _done
          ? FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Done'))
          : FilledButton.icon(
              onPressed: _busy ? null : _start,
              icon: const Icon(Icons.fingerprint_rounded),
              label: Text(_busy ? 'Waiting for Android…' : 'Unlock to start'),
            ),
      children: [
        const SignerCard(
          child: InfoRow(
            icon: Icons.visibility_outlined,
            title: 'View-only',
            detail: 'The key can recognise payments to this account. It cannot spend, and it never leaves Zigner.',
          ),
        ),
        if (_done) ...[const SizedBox(height: 16), const QuietNotice('Change detection is on.')],
        if (_error != null) ...[const SizedBox(height: 16), QuietNotice(_error!, warning: true)],
      ],
    ),
  );
}

class PracticeBackupScreen extends StatefulWidget {
  const PracticeBackupScreen({super.key});
  @override
  State<PracticeBackupScreen> createState() => _PracticeBackupScreenState();
}

class _PracticeBackupScreenState extends State<PracticeBackupScreen> with WidgetsBindingObserver {
  List<BackupQuestion>? _questions;
  bool _busy = false, _complete = false;
  String? _error;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused && !SeedVault.authenticationInProgress) {
      unawaited(const SeedVault().discardDraft().catchError((Object _) {}));
      if (mounted) setState(() => _questions = null);
    }
  }

  Future<void> _start() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final questions = await const SeedVault().practiceBackup();
      if (mounted) setState(() => _questions = questions);
    } catch (e) {
      if (mounted) setState(() => _error = vaultErrorMessage(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(const SeedVault().discardDraft().catchError((Object _) {}));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => SignerPage(
    onBack: () => Navigator.pop(context),
    title: _complete ? 'Your backup\nlooks right.' : 'Check your\npaper backup.',
    description: _complete
        ? 'All three words match. Keep your paper somewhere safe.'
        : 'Grab your paper. Zigner will ask for three words without showing the full phrase.',
    footer: _complete
        ? FilledButton(onPressed: () => Navigator.pop(context), child: const Text('Done'))
        : _questions == null
        ? FilledButton.icon(
            onPressed: _busy ? null : _start,
            icon: const Icon(Icons.fingerprint_rounded),
            label: Text(_busy ? 'Waiting for Android…' : 'Unlock to check backup'),
          )
        : null,
    children: [
      if (_complete)
        const Padding(
          padding: EdgeInsets.all(40),
          child: Icon(Icons.check_circle_outline_rounded, color: SignerColors.mint, size: 72),
        )
      else if (_questions != null)
        BackupQuiz(questions: _questions!, onComplete: () => setState(() => _complete = true))
      else
        const QuietNotice(
          'Android authentication is required to start this check. Your signer stays on this phone.',
        ),
      if (_error != null) ...[const SizedBox(height: 16), QuietNotice(_error!, warning: true)],
    ],
  );
}

class EraseSignerScreen extends StatefulWidget {
  const EraseSignerScreen({super.key, required this.onErased, this.pending = false});
  final VoidCallback onErased;
  final bool pending;
  @override
  State<EraseSignerScreen> createState() => _EraseSignerScreenState();
}

class _EraseSignerScreenState extends State<EraseSignerScreen> {
  final _confirmation = TextEditingController();
  bool _backup = false, _busy = false;
  late bool _pending = widget.pending;
  String? _error;
  @override
  void dispose() {
    _confirmation.dispose();
    super.dispose();
  }

  Future<void> _erase() async {
    if (_busy || (!_pending && (!_backup || _confirmation.text != 'erase'))) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      const vault = SeedVault();
      if (_pending) {
        await vault.finishErase();
      } else {
        await vault.erase(_confirmation.text);
      }
      if (mounted) widget.onErased();
    } catch (e) {
      if (mounted) {
        setState(() {
          if (e is PlatformException && e.code == 'ERASE_PENDING') _pending = true;
          _error = vaultErrorMessage(e);
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _recoveryPage(BuildContext context) => SignerPage(
    onBack: _busy || widget.pending ? null : () => Navigator.pop(context),
    title: 'Finish erasing your signer.',
    description: 'Erase was authorized. Zigner will finish removing the keys and encrypted files.',
    footer: FilledButton(
      onPressed: _busy ? null : _erase,
      child: Text(_busy ? 'Removing signer…' : 'Finish erasing'),
    ),
    children: [if (_error != null) QuietNotice(_error!, warning: true)],
  );

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy,
    child: _pending ? _recoveryPage(context) : _confirmationPage(context),
  );

  Widget _confirmationPage(BuildContext context) => SignerPage(
    onBack: _busy ? null : () => Navigator.pop(context),
    title: 'Erase this signer?',
    description: 'This removes the encryption key and signer from this phone. Recovery requires your words and any extra passphrase.',
    footer: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        FilledButton.icon(
          onPressed: _backup && _confirmation.text == 'erase' && !_busy ? _erase : null,
          style: FilledButton.styleFrom(backgroundColor: SignerColors.destructive),
          icon: const Icon(Icons.delete_outline_rounded),
          label: Text(_busy ? 'Waiting for Android…' : 'Erase signer'),
        ),
        const SizedBox(height: 8),
        TextButton(
          onPressed: _busy ? null : () => Navigator.pop(context),
          child: const Text('Keep signer'),
        ),
      ],
    ),
    children: [
      const QuietNotice(
        'Erasing can’t be undone. Check your paper backup before continuing.',
        warning: true,
      ),
      const SizedBox(height: 24),
      CheckboxListTile(
        contentPadding: EdgeInsets.zero,
        controlAffinity: ListTileControlAffinity.leading,
        title: const Text(
          'I have my recovery words and any extra passphrase backed up.',
          style: TextStyle(fontSize: 14),
        ),
        value: _backup,
        onChanged: _busy ? null : (v) => setState(() => _backup = v ?? false),
      ),
      const SizedBox(height: 20),
      TextField(
        controller: _confirmation,
        enabled: !_busy,
        autocorrect: false,
        enableSuggestions: false,
        onChanged: (_) => setState(() {}),
        decoration: const InputDecoration(labelText: 'Type erase to confirm'),
      ),
      if (_error != null) ...[const SizedBox(height: 16), QuietNotice(_error!, warning: true)],
    ],
  );
}
