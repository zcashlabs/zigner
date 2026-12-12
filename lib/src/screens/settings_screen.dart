import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../security/seed_vault.dart';
import '../security/vault_route.dart';
import '../theme/signer_theme.dart';
import '../widgets/backup_quiz.dart';
import '../widgets/vault_illustration.dart';
import 'account_export_screen.dart';

class SettingsScreen extends StatelessWidget {
  const SettingsScreen({
    super.key,
    required this.onLock,
    required this.onErased,
    this.backupChecked = false,
    this.version,
  });

  final VoidCallback onLock, onErased;
  final bool backupChecked;
  final String? version;

  @override
  Widget build(BuildContext context) => SignerPage(
    header: Row(
      children: [
        BackControl(onPressed: () => Navigator.pop(context)),
        const Expanded(child: Text('Settings', textAlign: TextAlign.center)),
        const SizedBox(width: 44),
      ],
    ),
    footer: OutlinedButton.icon(
      onPressed: () => Navigator.push<void>(
        context,
        VaultRoute(builder: (_) => EraseSignerScreen(onErased: onErased)),
      ),
      style: OutlinedButton.styleFrom(
        foregroundColor: Theme.of(context).colorScheme.error,
        side: BorderSide(color: Theme.of(context).colorScheme.error.withValues(alpha: .45)),
      ),
      icon: const Icon(Icons.delete_outline_rounded, size: 18),
      label: const Text('Erase this wallet'),
    ),
    children: [
      SignerCard(
        padding: const EdgeInsets.all(16),
        child: Row(
          children: [
            const ZignerMark(),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Main account', style: Theme.of(context).textTheme.headlineSmall),
                  Text('Zcash testnet · Account 0', style: Theme.of(context).textTheme.bodySmall),
                ],
              ),
            ),
          ],
        ),
      ),
      const SizedBox(height: 22),
      const Eyebrow('Backup & access'),
      const SizedBox(height: 8),
      SignerCard(
        padding: EdgeInsets.zero,
        child: Column(
          children: [
            _row(
              Icons.fact_check_outlined,
              'Practice backup check',
              backupChecked ? 'Backup checked' : 'Check three words from your paper',
              () => Navigator.push<void>(
                context,
                VaultRoute(builder: (_) => const PracticeBackupScreen()),
              ),
            ),
            const Divider(height: 1),
            _row(
              Icons.qr_code_2_rounded,
              'Connect Vizor',
              'Show your account code',
              () => Navigator.push<void>(
                context,
                VaultRoute(builder: (_) => const AccountExportScreen()),
              ),
            ),
            const Divider(height: 1),
            _row(
              Icons.lock_outline_rounded,
              'Lock now',
              'Needs your fingerprint or PIN to reopen',
              onLock,
            ),
          ],
        ),
      ),
      const SizedBox(height: 22),
      if (SignerAppearance.maybeOf(context) case final appearance?) ...[
        const Eyebrow('Appearance'),
        const SizedBox(height: 8),
        SegmentedButton<ThemeMode>(
          showSelectedIcon: false,
          style: ButtonStyle(
            minimumSize: const WidgetStatePropertyAll(Size(0, 44)),
            shape: WidgetStatePropertyAll(
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
            ),
            side: WidgetStatePropertyAll(BorderSide(color: Theme.of(context).colorScheme.outline)),
            backgroundColor: WidgetStateProperty.resolveWith((states) {
              final colors = Theme.of(context).colorScheme;
              return states.contains(WidgetState.selected)
                  ? colors.surface
                  : colors.surfaceContainerHighest;
            }),
            foregroundColor: WidgetStatePropertyAll(Theme.of(context).colorScheme.onSurface),
          ),
          segments: const [
            ButtonSegment(value: ThemeMode.light, label: Text('Light')),
            ButtonSegment(value: ThemeMode.dark, label: Text('Dark')),
            ButtonSegment(value: ThemeMode.system, label: Text('System')),
          ],
          selected: {appearance.mode},
          onSelectionChanged: (selection) async {
            try {
              await appearance.onChanged(selection.single);
            } catch (error) {
              if (context.mounted) {
                ScaffoldMessenger.of(context)
                    .showSnackBar(SnackBar(content: Text(vaultErrorMessage(error))));
              }
            }
          },
        ),
        const SizedBox(height: 22),
      ],
      const Eyebrow('About'),
      const SizedBox(height: 8),
      SignerCard(
        padding: EdgeInsets.zero,
        child: Column(
          children: [
            const ListTile(title: Text('Network'), trailing: Text('Zcash testnet')),
            if (version case final value?) ...[
              const Divider(height: 1),
              ListTile(title: const Text('Version'), trailing: Text(value)),
            ],
          ],
        ),
      ),
    ],
  );

  Widget _row(IconData icon, String title, String detail, VoidCallback action) => ListTile(
    leading: Icon(icon, size: 20),
    title: Text(title),
    subtitle: Text(detail),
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
    header: Row(
      children: [
        BackControl(onPressed: _busy ? null : () => Navigator.pop(context)),
        const Expanded(child: Text('Practice check', textAlign: TextAlign.center)),
        const SizedBox(width: 44),
      ],
    ),
    title: _complete ? 'Your backup is good.' : 'Is your paper still right?',
    description: _complete
        ? 'All three words match. Keep your paper somewhere safe.'
        : 'A quick check, every few months. Nothing changes in your wallet.',
    footer: _questions == null && !_complete
        ? FilledButton.icon(
            onPressed: _busy ? null : _start,
            style: ZignerTheme.goldButton,
            icon: const Icon(Icons.fingerprint_rounded),
            label: Text(_busy ? 'Waiting for Android…' : 'Unlock'),
          )
        : TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(_complete ? 'Done' : 'Stop practice'),
          ),
    children: [
      if (_complete)
        const VaultIllustration(VaultIllustrationKind.seal)
      else if (_questions != null)
        BackupQuiz(
          questions: _questions!,
          showCorrectAnswerFeedback: true,
          onComplete: () => setState(() => _complete = true),
        )
      else
        const QuietNotice('Unlock with Android to start the check.'),
      if (_error != null) ...[
        const SizedBox(height: 16),
        QuietNotice(_error!, tone: NoticeTone.danger),
      ],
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
    if (_busy || (!_pending && (!_backup || _confirmation.text != 'ERASE'))) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      const vault = SeedVault();
      if (_pending) {
        await vault.finishErase();
      } else {
        await vault.erase('erase');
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
    header: Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        BackControl(onPressed: _busy ? null : () => Navigator.pop(context)),
        const SignerChip("Can't be undone", tone: NoticeTone.danger),
      ],
    ),
    footer: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        FilledButton(
          onPressed: _backup && _confirmation.text == 'ERASE' && !_busy ? _erase : null,
          style: ZignerTheme.dangerButton(context),
          child: Text(_busy ? 'Waiting for Android…' : 'Erase wallet'),
        ),
        const SizedBox(height: 10),
        TextButton(
          onPressed: _busy ? null : () => Navigator.pop(context),
          child: const Text('Keep my wallet'),
        ),
      ],
    ),
    children: [
      const Eyebrow('Erase'),
      const SizedBox(height: 12),
      Text('Erase this wallet from this phone?', style: Theme.of(context).textTheme.displaySmall),
      const SizedBox(height: 18),
      const SignerCard(
        padding: EdgeInsets.symmetric(horizontal: 16),
        child: Column(
          children: [
            InfoRow(
              icon: Icons.delete_outline,
              title: 'Your keys are deleted here',
              detail: 'This phone can no longer sign.',
            ),
            Divider(height: 1),
            InfoRow(
              icon: Icons.edit_outlined,
              title: 'Your paper brings it back',
              detail: 'Your ZEC stays on the network. Restore any time with your words.',
            ),
            Divider(height: 1),
            InfoRow(
              icon: Icons.error_outline,
              title: 'No paper, no way back',
              detail: 'Without your recovery words, you can lose access to your funds.',
            ),
          ],
        ),
      ),
      const SizedBox(height: 12),
      CheckboxListTile(
        contentPadding: EdgeInsets.zero,
        controlAffinity: ListTileControlAffinity.leading,
        title: const Text('I have my recovery words and any extra passphrase written down.'),
        value: _backup,
        onChanged: _busy ? null : (value) => setState(() => _backup = value == true),
      ),
      const SizedBox(height: 14),
      TextField(
        controller: _confirmation,
        enabled: !_busy,
        autocorrect: false,
        enableSuggestions: false,
        textCapitalization: TextCapitalization.characters,
        onChanged: (_) => setState(() {}),
        style: const TextStyle(fontFamily: 'GeistMono', letterSpacing: 1.5),
        decoration: const InputDecoration(labelText: 'Type ERASE to confirm'),
      ),
      if (_error case final error?) ...[
        const SizedBox(height: 12),
        QuietNotice(error, tone: NoticeTone.danger),
      ],
    ],
  );
}
