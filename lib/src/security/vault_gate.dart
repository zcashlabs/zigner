import 'package:material_ui/material_ui.dart';

import '../rust/api/vizor.dart' as vizor;
import '../screens/home_screen.dart';
import '../screens/provision_screen.dart';
import '../screens/settings_screen.dart';
import '../theme/signer_theme.dart';
import '../widgets/vault_illustration.dart';
import 'seed_vault.dart';

/// Wipes the viewing keys held in Rust for the unlocked session. Replaced in
/// widget tests, which run without the native library.
@visibleForTesting
void Function() wipeReviewSession = _wipeReviewSession;

void _wipeReviewSession() {
  try {
    vizor.clearReviewSession();
  } catch (_) {
    // Only without the native library. Android also wipes on stop.
  }
}

class VaultGate extends StatefulWidget {
  const VaultGate({super.key});
  @override
  State<VaultGate> createState() => _VaultGateState();
}

class _VaultGateState extends State<VaultGate> with WidgetsBindingObserver {
  Future<VaultStatus> _status = _readStatus();

  // A lifecycle transition can supersede this future before Flutter builds its listener.
  static Future<VaultStatus> _readStatus() => const SeedVault().status()..ignore();
  bool _unlocked = false;

  /// What the last unlock reported: whether this session labels change.
  bool? _sessionDetection;
  bool _backgroundDuringAuthentication = false;
  bool _needsRetryOnResume = false;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    SeedVault.authenticationCompleted.addListener(_authenticationFinished);
    SeedVault.sessionInterrupted.addListener(_interrupted);
  }

  @override
  void dispose() {
    SeedVault.sessionInterrupted.removeListener(_interrupted);
    SeedVault.authenticationCompleted.removeListener(_authenticationFinished);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _needsRetryOnResume) {
      _refresh();
    }
    if ((state == AppLifecycleState.paused || state == AppLifecycleState.detached) && _unlocked) {
      if (SeedVault.authenticationInProgress) {
        // A system credential Activity may pause Flutter. Keep its route until
        // it completes, but don't retain the session if that unlock is cancelled.
        _backgroundDuringAuthentication = true;
      } else {
        _lock();
      }
    }
  }

  void _authenticationFinished() {
    if (!_backgroundDuringAuthentication) return;
    _backgroundDuringAuthentication = false;
    if (!SeedVault.authenticationCompleted.value.succeeded) _lock();
  }

  /// Android discarded a result after authorization: lock unconditionally,
  /// whether or not Flutter saw the app pause.
  void _interrupted() {
    _backgroundDuringAuthentication = false;
    if (SeedVault.needsStatusReconciliation && !_unlocked) {
      _erased();
    } else {
      _lock();
    }
  }

  void _lock() {
    SeedVault.endSession();
    wipeReviewSession();
    if (!mounted || !_unlocked) return;
    Navigator.of(context).popUntil((r) => r.isFirst);
    _refresh();
  }

  void _refresh({bool provisioned = false}) => setState(() {
    _unlocked = provisioned;
    _sessionDetection = null;
    _status = _readStatus();
  });
  void _erased() {
    SeedVault.endSession();
    wipeReviewSession();
    Navigator.of(context).popUntil((r) => r.isFirst);
    _refresh();
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<VaultStatus>(
    future: _status,
    builder: (context, snapshot) {
      if (snapshot.hasError) {
        return SignerPage(
          title: 'Couldn’t open the vault.',
          footer: FilledButton(onPressed: _refresh, child: const Text('Try again')),
          children: [QuietNotice(vaultErrorMessage(snapshot.error!), warning: true)],
        );
      }
      final status = snapshot.data;
      if (status == null || snapshot.connectionState == ConnectionState.waiting) {
        return const Scaffold(body: Center(child: CircularProgressIndicator()));
      }
      _needsRetryOnResume = !status.ready;
      if (status.erasePending) {
        return EraseSignerScreen(onErased: _erased, pending: true);
      }
      if (status.hasSigner && status.ready) {
        if (!_unlocked) {
          return UnlockScreen(
            onUnlocked: (on) => setState(() {
              _unlocked = true;
              _sessionDetection = on;
            }),
          );
        }
        return HomeScreen(
          vaultStatus: _sessionDetection == null
              ? status
              : status.withChangeDetection(_sessionDetection!),
          onLock: _lock,
          onErased: _erased,
        );
      }
      return ProvisionScreen(
        status: status,
        onProvisioned: () => _refresh(provisioned: true),
        onRetry: _refresh,
      );
    },
  );
}

class UnlockScreen extends StatefulWidget {
  const UnlockScreen({super.key, required this.onUnlocked});

  /// Called with whether change detection is on for this session.
  final ValueChanged<bool> onUnlocked;
  @override
  State<UnlockScreen> createState() => _UnlockScreenState();
}

class _UnlockScreenState extends State<UnlockScreen> {
  bool _busy = false;
  String? _error;
  Future<void> _unlock() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final changeDetection = await const SeedVault().unlock();
      if (mounted) widget.onUnlocked(changeDetection);
    } catch (e) {
      if (mounted) setState(() => _error = vaultErrorMessage(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Theme(
    data: ZignerTheme.build(Brightness.dark),
    child: Builder(
      builder: (context) => SignerPage(
        header: const Row(
          children: [
            Expanded(child: ZignerBrand()),
            SizedBox(width: 12),
            SignerChip('Locked'),
          ],
        ),
        footer: FilledButton.icon(
          onPressed: _busy ? null : _unlock,
          style: ZignerTheme.goldButton,
          icon: const Icon(Icons.fingerprint_rounded, size: 20),
          label: Text(_busy ? 'Waiting for Android…' : 'Unlock'),
        ),
        children: [
          SizedBox(height: (MediaQuery.sizeOf(context).height * .24).clamp(60.0, 200.0)),
          const VaultIllustration(VaultIllustrationKind.lock, width: 260, height: 160),
          const SizedBox(height: 18),
          Text(
            'Zigner is locked.',
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.displaySmall,
          ),
          const SizedBox(height: 10),
          Text(
            'Your keys are sealed. Unlock with your fingerprint or PIN to continue.',
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodyLarge,
          ),
          if (_error case final error?) ...[
            const SizedBox(height: 16),
            QuietNotice(error, tone: NoticeTone.danger),
          ],
        ],
      ),
    ),
  );
}

/// Removes app content from rendering and accessibility while Android is inactive.
class PrivacyShield extends StatefulWidget {
  const PrivacyShield({super.key, required this.child});
  final Widget child;
  @override
  State<PrivacyShield> createState() => _PrivacyShieldState();
}

class _PrivacyShieldState extends State<PrivacyShield> with WidgetsBindingObserver {
  late bool _hidden = switch (WidgetsBinding.instance.lifecycleState) {
    null || AppLifecycleState.resumed => false,
    _ => true,
  };
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (mounted) setState(() => _hidden = state != AppLifecycleState.resumed);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Stack(
    fit: StackFit.expand,
    children: [
      Offstage(
        offstage: _hidden,
        child: TickerMode(enabled: !_hidden, child: widget.child),
      ),
      if (_hidden)
        ColoredBox(
          color: Theme.of(context).scaffoldBackgroundColor,
          child: const Center(child: Icon(Icons.lock_outline, size: 40)),
        ),
    ],
  );
}
