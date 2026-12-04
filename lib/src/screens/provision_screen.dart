import 'dart:async';

import 'package:flutter/foundation.dart';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../security/seed_vault.dart';
import '../theme/signer_theme.dart';
import '../widgets/backup_quiz.dart';
import '../widgets/vault_illustration.dart';
import '../widgets/word_grid.dart';
import 'account_export_screen.dart';

enum _SetupStep {
  welcome,
  safety,
  choose,
  tips,
  words,
  verify,
  import,
  passphrase,
  found,
  protect,
  ready,
}

class ProvisionScreen extends StatefulWidget {
  const ProvisionScreen({
    super.key,
    required this.status,
    required this.onProvisioned,
    required this.onRetry,
  });
  final VaultStatus status;
  final VoidCallback onProvisioned, onRetry;
  @override
  State<ProvisionScreen> createState() => _ProvisionScreenState();
}

class _ProvisionScreenState extends State<ProvisionScreen>
    with WidgetsBindingObserver {
  static const _vault = SeedVault();
  final _words = List.generate(24, (_) => TextEditingController());
  final _wordFocus = List.generate(24, (_) => FocusNode());
  int _wordCount = 24;
  int? _activeWord;
  List<String> _wordList = const [];

  String get _phrase =>
      _words.take(_wordCount).map((word) => word.text.trim()).join(' ');
  int get _filledWordCount => _words
      .take(_wordCount)
      .where((word) => word.text.trim().isNotEmpty)
      .length;
  int get _recognizedWordCount => _wordList.isEmpty
      ? _filledWordCount
      : _words
            .take(_wordCount)
            .where((word) => _wordList.contains(word.text.trim().toLowerCase()))
            .length;

  final _passphrase = TextEditingController();
  final _passphraseConfirmation = TextEditingController();
  _SetupStep _step = _SetupStep.welcome;
  RecoveryDraft? _draft;
  PhraseInspection? _inspection;
  Future<void>? _inspectionPending;
  Timer? _debounce;
  bool _busy = false,
      _revealed = false,
      _usePassphrase = false,
      _verified = false;
  int _epoch = 0;
  String? _error;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    for (final (index, focus) in _wordFocus.indexed) {
      focus.addListener(() {
        if (focus.hasFocus && mounted) setState(() => _activeWord = index);
      });
    }
    unawaited(_loadWordList());
  }

  Future<void> _loadWordList() async {
    final source = await rootBundle.loadString(
      'android/app/src/main/res/raw/bip39_english.txt',
    );
    if (mounted) {
      setState(() => _wordList = source.trim().split(RegExp(r'\s+')));
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if ((state == AppLifecycleState.paused ||
            state == AppLifecycleState.detached) &&
        _step != _SetupStep.ready) {
      _epoch++;
      // A credential Activity may pause Flutter. Native retains only that operation.
      if (!_busy) _reset();
    }
  }

  void _clearInputs() {
    for (final word in _words) {
      word.clear();
    }
    _activeWord = null;
    _passphrase.clear();
    _passphraseConfirmation.clear();
  }

  void _reset({_SetupStep next = _SetupStep.choose}) {
    _debounce?.cancel();
    _clearInputs();
    unawaited(_vault.discardDraft().catchError((Object _) {}));
    if (mounted) {
      setState(() {
        _draft = null;
        _inspection = null;
        _step = next;
        _error = null;
        _revealed = false;
        _verified = false;
        _usePassphrase = false;
      });
    }
  }

  void _go(_SetupStep step) => setState(() {
    _step = step;
    _error = null;
  });
  void _phraseChanged() {
    _debounce?.cancel();
    if (mounted) setState(() => _inspection = null);
    if (_step == _SetupStep.import &&
        !_busy &&
        _filledWordCount == _wordCount) {
      _debounce = Timer(const Duration(milliseconds: 250), () {
        _inspectionPending ??= _inspect();
      });
    }
  }

  Future<void> _inspect() async {
    final text = _phrase;
    final epoch = _epoch;
    try {
      final info = await _vault.inspectPhrase(text);
      if (mounted &&
          text == _phrase &&
          epoch == _epoch &&
          _step == _SetupStep.import) {
        setState(() {
          _inspection = info;
          _error = null;
        });
      }
    } catch (e) {
      if (mounted && text == _phrase && epoch == _epoch) {
        setState(() => _error = vaultErrorMessage(e));
      }
    } finally {
      _inspectionPending = null;
      if (mounted && text != _phrase && _step == _SetupStep.import && !_busy) {
        _phraseChanged();
      }
    }
  }

  Future<void> _run(
    Future<void> Function() operation, {
    bool authenticating = false,
  }) async {
    if (_busy) return;
    final epoch = _epoch;
    _debounce?.cancel();
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await _inspectionPending;
      if (!mounted || (!authenticating && epoch != _epoch)) return;
      await operation();
    } catch (e) {
      if (mounted) setState(() => _error = vaultErrorMessage(e));
    } finally {
      if (mounted && !authenticating && epoch != _epoch) _reset();
      if (mounted) setState(() => _busy = false);
    }
  }

  bool _validPassphrase() {
    if (_usePassphrase &&
        (_passphrase.text.isEmpty ||
            _passphrase.text != _passphraseConfirmation.text)) {
      setState(
        () => _error = 'Enter the same extra passphrase in both fields, or turn this option off.',
      );
      return false;
    }
    return true;
  }

  Future<void> _generate() async {
    if (!_validPassphrase()) return;
    final epoch = _epoch;
    await _run(() async {
      final draft = await _vault.generate(
        passphrase: _usePassphrase ? _passphrase.text : '',
      );
      _clearInputs();
      if (!mounted || epoch != _epoch) return;
      setState(() {
        _draft = draft;
        _step = _SetupStep.words;
        _revealed = false;
      });
    });
  }

  Future<void> _prepareImport() async {
    if (!_validPassphrase()) return;
    final epoch = _epoch;
    await _run(() async {
      await _vault.prepareImport(
        _phrase,
        passphrase: _usePassphrase ? _passphrase.text : '',
      );
      _clearInputs();
      if (mounted && epoch == _epoch) _go(_SetupStep.found);
    });
  }

  Future<void> _save() => _run(() async {
    await _vault.save();
    _draft = null;
    _clearInputs();
    if (mounted) _go(_SetupStep.ready);
  }, authenticating: true);
  void _back() {
    if (_busy) return;
    switch (_step) {
      case _SetupStep.safety:
        _go(_SetupStep.welcome);
      case _SetupStep.choose:
        _go(_SetupStep.safety);
      case _SetupStep.found:
        _reset(next: _SetupStep.import);
      case _SetupStep.passphrase:
        _go(_SetupStep.import);
        _phraseChanged();
      case _SetupStep.verify:
        _run(() async {
          await _vault.restartBackupCheck();
          if (mounted) {
            setState(() {
              _verified = false;
              _revealed = false;
              _step = _SetupStep.words;
            });
          }
        });
      default:
        _reset();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _debounce?.cancel();
    for (final focus in _wordFocus) {
      focus.dispose();
    }
    unawaited(_vault.discardDraft().catchError((Object _) {}));
    _draft = null;
    for (final c in [..._words, _passphrase, _passphraseConfirmation]) {
      c.clear();
      c.dispose();
    }
    super.dispose();
  }

  Widget _primary(String text, VoidCallback? action, {IconData? icon}) =>
      FilledButton(
        onPressed: _busy ? null : action,
        child: _busy
            ? const SizedBox(
                width: 22,
                height: 22,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  if (icon != null) ...[
                    Icon(icon, size: 21),
                    const SizedBox(width: 10),
                  ],
                  Flexible(child: Text(text)),
                ],
              ),
      );
  Widget _actions(List<Widget> children) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      if (_error != null) ...[
        QuietNotice(_error!, warning: true),
        const SizedBox(height: 12),
      ],
      ...children,
    ],
  );
  Widget _brand() => const Row(
    children: [
      Expanded(child: ZignerBrand()),
      SizedBox(width: 12),
      TestnetBadge(),
    ],
  );
  @override
  Widget build(BuildContext context) {
    final blocked = !widget.status.ready || widget.status.hasSigner;
    if (blocked) {
      return SignerPage(
        title: 'One thing to fix first.',
        description: 'Zigner needs a screen lock and authenticated hardware storage to protect your signer.',
        footer: _actions([
          _primary(
            'Open security settings',
            () => _run(_vault.openSecuritySettings),
          ),
          const SizedBox(height: 12),
          OutlinedButton(
            onPressed: widget.onRetry,
            child: const Text('Check again'),
          ),
        ]),
        children: [
          QuietNotice(
            widget.status.error ?? 'Your stored signer could not be opened. Keep your offline recovery backup.',
            warning: true,
          ),
        ],
      );
    }
    if (_step == _SetupStep.ready) {
      return AccountExportScreen(onDone: widget.onProvisioned);
    }
    final progress = switch (_step) {
      _SetupStep.tips => 1,
      _SetupStep.words => 2,
      _SetupStep.verify => 3,
      _SetupStep.protect => 4,
      _ => null,
    };
    final stepLabel = switch (_step) {
      _SetupStep.tips => 'Step 1 of 4 · Get ready',
      _SetupStep.words => 'Step 2 of 4 · Write',
      _SetupStep.verify when !_verified => 'Step 3 of 4 · Check',
      _SetupStep.protect => 'Step 4 of 4 · Protect',
      _ => null,
    };
    final restoring = {
      _SetupStep.import,
      _SetupStep.passphrase,
      _SetupStep.found,
    }.contains(_step);
    final backupGood = _step == _SetupStep.verify && _verified;
    final (title, description) = switch (_step) {
      _SetupStep.welcome => (
        'Sign Zcash,\ncalmly and offline.',
        'Your keys stay on this phone. Your computer prepares a payment, you check it here, and you pass the signature back by QR code.',
      ),
      _SetupStep.safety => (
        'Let’s check this\nphone is ready.',
        'A few protections before your keys move in.',
      ),
      _SetupStep.choose => (
        'How would you\nlike to start?',
        'A new signer or a recovery phrase you already have. Both stay on this phone.',
      ),
      _SetupStep.tips => (
        'Grab a pen and paper.',
        "Next you'll see 24 words. Writing them down is the only way to get your wallet back if this phone is lost.",
      ),
      _SetupStep.words => (
        'Write down your 24 words.',
        "In order, one by one. Take your time — there's no rush.",
      ),
      _SetupStep.verify => (
        _verified ? 'Your backup is good.' : "Let's check your paper.",
        _verified
            ? 'Keep the paper somewhere safe and dry — like where you keep your passport. A second copy in another place is even better.'
            : 'Look at your paper and pick the right word. Three quick questions.',
      ),
      _SetupStep.import => (
        'Enter your words.',
        "Type each word from your paper in order. We'll suggest matches as you go.",
      ),
      _SetupStep.passphrase => (
        'Did you also use an extra passphrase?',
        'Some people add an extra passphrase to their recovery words. If you never did, choose No.',
      ),
      _SetupStep.found => (
        'Your recovery words are valid.',
        'Protect this signer, then connect it to Vizor to check the account.',
      ),
      _SetupStep.protect => (
        'Lock your wallet to this phone.',
        'Android will ask for your fingerprint or PIN to protect this wallet.',
      ),
      _SetupStep.ready => (
        'Your signer\nis ready.',
        'Your keys are protected on this phone. Connect to Vizor when you’re ready to make a testnet payment.',
      ),
    };
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop &&
            _step != _SetupStep.welcome &&
            _step != _SetupStep.ready) {
          _back();
        }
      },
      child: SignerPage(
        header: restoring
            ? Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  BackControl(onPressed: _busy ? null : _back),
                  switch (_step) {
                    _SetupStep.import => Text(
                      '$_recognizedWordCount of $_wordCount words',
                      style: const TextStyle(
                        fontFamily: 'GeistMono',
                        fontSize: 12,
                      ),
                    ),
                    _SetupStep.passphrase => SignerChip(
                      '$_wordCount words OK',
                      tone: NoticeTone.success,
                    ),
                    _ => const TestnetBadge(),
                  },
                ],
              )
            : progress != null
            ? SetupProgress(step: progress, onBack: _back)
            : (_step == _SetupStep.welcome || _step == _SetupStep.ready)
            ? _brand()
            : null,
        onBack: _back,
        title: stepLabel == null && !backupGood && !restoring ? title : null,
        description: stepLabel == null && !backupGood && !restoring
            ? description
            : null,
        footer: _actions(_footer()),
        children: [
          if (_step == _SetupStep.protect)
            const VaultIllustration(
              VaultIllustrationKind.lock,
              width: 140,
              height: 100,
            ),
          if (backupGood) ...[
            SizedBox(
              height: (MediaQuery.sizeOf(context).height * .27).clamp(
                80.0,
                230.0,
              ),
            ),
            const VaultIllustration(VaultIllustrationKind.seal, height: 160),
            Text(
              title,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.displaySmall,
            ),
            const SizedBox(height: 12),
            Text(
              description,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodyLarge,
            ),
          ],
          if (restoring || stepLabel != null) ...[
            Eyebrow(restoring ? 'Restore' : stepLabel!),
            const SizedBox(height: 8),
            Text(title, style: Theme.of(context).textTheme.displaySmall),
            const SizedBox(height: 12),
            Text(description, style: Theme.of(context).textTheme.bodyLarge),
            const SizedBox(height: 20),
          ],
          ..._contents(),
        ],
      ),
    );
  }

  List<Widget> _contents() => switch (_step) {
    _SetupStep.welcome => [
      const SizedBox(height: 12),
      SignerCard(
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceAround,
          children: [
            Expanded(child: _diagram(Icons.laptop_rounded, 'Vizor')),
            const Expanded(
              child: Column(
                children: [
                  Icon(
                    Icons.qr_code_2_rounded,
                    size: 32,
                    color: SignerColors.mint,
                  ),
                  SizedBox(height: 10),
                  Text(
                    'QR ONLY',
                    style: TextStyle(fontSize: 10, letterSpacing: 1.2),
                  ),
                ],
              ),
            ),
            Expanded(
              child: _diagram(Icons.phone_android_rounded, 'This phone'),
            ),
          ],
        ),
      ),
      const SizedBox(height: 28),
      const QuietNotice(
        'Early testnet prototype. Don’t use it for real funds.',
        warning: true,
      ),
    ],
    _SetupStep.safety => [
      SignerCard(
        child: Column(
          children: [
            const InfoRow(
              icon: Icons.lock_outline_rounded,
              title: 'Screen lock is set',
              detail: 'Android will ask for your fingerprint or device screen lock.',
            ),
            const Divider(),
            InfoRow(
              icon: Icons.memory_rounded,
              title: widget.status.protectionLabel,
              detail: 'The encryption key is protected by verified hardware.',
            ),
            const Divider(),
            InfoRow(
              icon: widget.status.internetPermission
                  ? Icons.developer_mode_rounded
                  : Icons.wifi_off_rounded,
              title: widget.status.internetPermission
                  ? 'Development connection enabled'
                  : 'No app network permission',
              detail: widget.status.internetPermission
                  ? 'This debug build allows Flutter development tools. Disconnect USB and use a release build for offline use.'
                  : 'This build exchanges requests and signatures by QR.',
              color: widget.status.internetPermission
                  ? SignerColors.gold
                  : SignerColors.mint,
            ),
          ],
        ),
      ),
      const SizedBox(height: 20),
      const QuietNotice(
        'For an offline signing session, turn on airplane mode and turn off Wi-Fi and Bluetooth.',
      ),
    ],
    _SetupStep.choose => [
      _choice(
        Icons.add_rounded,
        'Create a new signer',
        'A fresh set of 24 recovery words.\nYou’ll need a pen and about five minutes.',
        () => _go(_SetupStep.tips),
        recommended: true,
      ),
      const SizedBox(height: 16),
      _choice(
        Icons.key_rounded,
        'I have a recovery phrase',
        'Restore from 12, 15, 18, 21, or 24 English recovery words.',
        () => _go(_SetupStep.import),
      ),
      const SizedBox(height: 24),
      const QuietNotice(
        'Keep your paper backup offline. Anyone with your recovery words can control your signer.',
      ),
    ],
    _SetupStep.tips => [
      const SignerCard(
        padding: EdgeInsets.symmetric(horizontal: 16),
        child: Column(
          children: [
            InfoRow(
              icon: Icons.edit_outlined,
              title: 'Write them by hand',
              detail: 'Keep each word next to its number.',
            ),
            Divider(height: 1),
            InfoRow(
              icon: Icons.no_photography_outlined,
              title: 'No photos or screenshots',
              detail: 'Zigner blocks screenshots. Photos can end up in cloud backups.',
            ),
            Divider(height: 1),
            InfoRow(
              icon: Icons.visibility_off_outlined,
              title: 'Find a private spot',
              detail: 'Make sure no one can see your screen.',
            ),
          ],
        ),
      ),
      const SizedBox(height: 16),
      SignerCard(
        padding: EdgeInsets.zero,
        child: ExpansionTile(
          title: const Text('Advanced: extra passphrase'),
          subtitle: const Text('Optional. Most people should skip this.'),
          childrenPadding: const EdgeInsets.symmetric(horizontal: 16),
          onExpansionChanged: (expanded) {
            if (!expanded && _usePassphrase) {
              setState(() {
                _usePassphrase = false;
                _passphrase.clear();
                _passphraseConfirmation.clear();
              });
            }
          },
          children: [_passphraseFields(creating: true)],
        ),
      ),
    ],
    _SetupStep.words => [
      if (_revealed)
        WordGrid(words: _draft!.words)
      else
        SignerCard(
          padding: EdgeInsets.zero,
          child: ColoredBox(
            color: Theme.of(context).colorScheme.surfaceContainerHighest,
            child: ConstrainedBox(
              constraints: BoxConstraints(
                minHeight: MediaQuery.sizeOf(context).height >= 800 ? 420 : 250,
              ),
              child: Center(
                child: Container(
                  constraints: const BoxConstraints(maxWidth: 260),
                  padding: const EdgeInsets.all(16),
                  child: SignerCard(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        FilledButton.icon(
                          onPressed: () => setState(() => _revealed = true),
                          icon: const Icon(Icons.visibility_outlined, size: 18),
                          label: const Text('Show my words'),
                        ),
                        const SizedBox(height: 12),
                        Text(
                          'They hide again when you leave this screen.',
                          textAlign: TextAlign.center,
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
    ],
    _SetupStep.verify =>
      _verified
          ? const []
          : [
              BackupQuiz(
                questions: _draft!.questions,
                onComplete: () => setState(() => _verified = true),
              ),
            ],
    _SetupStep.import => [_restoreWords()],
    _SetupStep.passphrase => [
      for (final (value, title, detail) in [
        (false, 'No, just my words', 'Most people choose this.'),
        (true, 'Yes, I added one', 'Use the same extra passphrase.'),
      ]) ...[
        SignerCard(
          padding: EdgeInsets.zero,
          child: ListTile(
            leading: Icon(
              _usePassphrase == value
                  ? Icons.radio_button_checked
                  : Icons.radio_button_unchecked,
            ),
            title: Text(title),
            subtitle: Text(detail),
            selected: _usePassphrase == value,
            onTap: _busy
                ? null
                : () => setState(() {
                    _usePassphrase = value;
                    _passphrase.clear();
                    _passphraseConfirmation.clear();
                  }),
          ),
        ),
        const SizedBox(height: 10),
      ],
      if (_usePassphrase) ...[
        _secretField(_passphrase, 'Extra passphrase', obscure: true),
        const SizedBox(height: 10),
        _secretField(
          _passphraseConfirmation,
          'Confirm extra passphrase',
          obscure: true,
        ),
        const SizedBox(height: 12),
      ],
      const QuietNotice(
        "A different passphrase opens a different wallet. Use the exact passphrase from your backup.",
      ),
    ],
    _SetupStep.found => const [
      SignerCard(
        padding: EdgeInsets.symmetric(horizontal: 16),
        child: InfoRow(
          icon: Icons.check_circle_outline,
          title: 'Main account',
          detail: 'Zcash testnet · Account 0',
        ),
      ),
    ],
    _SetupStep.protect => [
      SignerCard(
        child: Column(
          children: [
            InfoRow(
              icon: Icons.security_outlined,
              title: 'Protected by the secure chip',
              detail: widget.status.protectionLabel,
            ),
            const InfoRow(
              icon: Icons.lock_outline,
              title: 'Encrypted on this phone',
              detail: 'Fresh unlock needed every time you sign.',
            ),
            const InfoRow(
              icon: Icons.cloud_off_outlined,
              title: 'Never backed up online',
              detail: 'Keep your paper recovery backup.',
            ),
          ],
        ),
      ),
    ],
    _SetupStep.ready => const [],
  };
  List<Widget> _footer() => switch (_step) {
    _SetupStep.welcome => [
      _primary(
        'Get started',
        () => _go(_SetupStep.safety),
        icon: Icons.arrow_forward_rounded,
      ),
    ],
    _SetupStep.safety => [_primary('Continue', () => _go(_SetupStep.choose))],
    _SetupStep.choose => [],
    _SetupStep.tips => [_primary("I'm ready — show my words", _generate)],
    _SetupStep.words => [
      if (_revealed)
        Row(
          children: [
            Expanded(
              child: OutlinedButton(
                onPressed: () => setState(() => _revealed = false),
                child: const Text('Hide'),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              flex: 2,
              child: _primary(
                "I've written them down",
                () => setState(() {
                  _revealed = false;
                  _step = _SetupStep.verify;
                }),
              ),
            ),
          ],
        )
      else
        _primary("I've written them all down", null),
    ],
    _SetupStep.verify =>
      _verified
          ? [
              _primary('Continue', () {
                _draft = null;
                _go(_SetupStep.protect);
              }),
            ]
          : [
              if (kDebugMode)
                OutlinedButton(
                  onPressed: _busy
                      ? null
                      : () => _run(() async {
                          await _vault.skipBackupCheckForDebug();
                          if (mounted) {
                            _draft = null;
                            _go(_SetupStep.protect);
                          }
                        }),
                  child: const Text('Skip backup check · debug only'),
                ),
              TextButton(
                onPressed: _busy ? null : _back,
                child: const Text('I need to see my words again'),
              ),
            ],
    _SetupStep.import => [
      _primary(
        _inspection?.valid == true
            ? 'Continue'
            : 'Continue after all $_wordCount words',
        _inspection?.valid == true ? () => _go(_SetupStep.passphrase) : null,
      ),
    ],
    _SetupStep.passphrase => [_primary('Continue', _prepareImport)],
    _SetupStep.found => [
      _primary('Continue', () => _go(_SetupStep.protect)),
      TextButton(
        onPressed: _busy ? null : () => _reset(next: _SetupStep.import),
        child: const Text('Check my words'),
      ),
    ],
    _SetupStep.protect => [
      _primary(
        'Lock with fingerprint or PIN',
        _save,
        icon: Icons.fingerprint_rounded,
      ),
    ],
    _SetupStep.ready => const [],
  };
  Widget _diagram(IconData icon, String text) => Column(
    children: [
      Container(
        padding: const EdgeInsets.all(18),
        decoration: BoxDecoration(
          color: Theme.of(context).colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(18),
        ),
        child: Icon(icon, size: 32, color: SignerColors.mint),
      ),
      const SizedBox(height: 12),
      Text(text, style: const TextStyle(fontSize: 13)),
    ],
  );
  Widget _choice(
    IconData icon,
    String title,
    String detail,
    VoidCallback action, {
    bool recommended = false,
  }) => Material(
    color: Theme.of(context).colorScheme.surface,
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(22),
      side: BorderSide(
        color: recommended
            ? SignerColors.mint.withValues(alpha: .5)
            : Theme.of(context).colorScheme.outline,
      ),
    ),
    clipBehavior: Clip.antiAlias,
    child: InkWell(
      onTap: action,
      child: Padding(
        padding: const EdgeInsets.all(22),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(icon, color: SignerColors.mint, size: 28),
                const Spacer(),
                if (recommended)
                  const Text(
                    'RECOMMENDED',
                    style: TextStyle(
                      color: SignerColors.mint,
                      fontSize: 10,
                      letterSpacing: 1,
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 20),
            Text(
              title,
              style: Theme.of(context).textTheme.headlineSmall
                  ?.copyWith(fontSize: 20),
            ),
            const SizedBox(height: 10),
            Text(detail, style: const TextStyle(fontSize: 14, height: 1.6)),
            const SizedBox(height: 16),
            const Align(
              alignment: Alignment.centerRight,
              child: Icon(
                Icons.arrow_forward_rounded,
                size: 20,
                color: SignerColors.mint,
              ),
            ),
          ],
        ),
      ),
    ),
  );
  Widget _passphraseFields({required bool creating}) => Column(
    children: [
      SwitchListTile(
        contentPadding: EdgeInsets.zero,
        title: Text(
          creating ? 'Add an extra passphrase' : 'I used an extra passphrase',
          style: const TextStyle(fontSize: 15),
        ),
        subtitle: const Text(
          'Optional · advanced',
          style: TextStyle(fontSize: 12),
        ),
        value: _usePassphrase,
        onChanged: _busy
            ? null
            : (v) => setState(() {
                _usePassphrase = v;
                _passphrase.clear();
                _passphraseConfirmation.clear();
              }),
      ),
      if (_usePassphrase) ...[
        const SizedBox(height: 12),
        _secretField(_passphrase, 'Extra passphrase', obscure: true),
        const SizedBox(height: 12),
        _secretField(
          _passphraseConfirmation,
          'Confirm extra passphrase',
          obscure: true,
        ),
        const SizedBox(height: 16),
        const QuietNotice(
          'Every passphrase opens a different signer. There’s no wrong-passphrase warning or reset. Back it up separately from your words.',
          warning: true,
        ),
      ],
    ],
  );
  Widget _restoreWords() {
    final index = _activeWord;
    final prefix = index == null ? '' : _words[index].text.trim().toLowerCase();
    final suggestions = prefix.isEmpty
        ? const <String>[]
        : _wordList
              .where((word) => word != prefix && word.startsWith(prefix))
              .take(5);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        LayoutBuilder(
          builder: (context, constraints) {
            final theme = Theme.of(context);
            final columns = MediaQuery.textScalerOf(context).scale(12) > 15
                ? 3
                : 5;
            final width = (constraints.maxWidth - (columns - 1) * 6) / columns;
            return Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final count in [12, 15, 18, 21, 24])
                  SizedBox(
                    width: width,
                    child: Semantics(
                      selected: _wordCount == count,
                      child: OutlinedButton(
                        style: OutlinedButton.styleFrom(
                          minimumSize: const Size(0, 44),
                          padding: const EdgeInsets.symmetric(horizontal: 2),
                          backgroundColor: _wordCount == count
                              ? theme.colorScheme.primary
                              : theme.colorScheme.surface,
                          foregroundColor: _wordCount == count
                              ? theme.colorScheme.onPrimary
                              : theme.colorScheme.onSurface,
                          textStyle: const TextStyle(
                            fontFamily: 'Geist',
                            fontSize: 12,
                          ),
                        ),
                        onPressed: _busy
                            ? null
                            : () {
                                FocusScope.of(context).unfocus();
                                for (final word in _words.skip(count)) {
                                  word.clear();
                                }
                                setState(() {
                                  _wordCount = count;
                                  _activeWord = null;
                                });
                                _phraseChanged();
                              },
                        child: Text(
                          '$count words',
                          textAlign: TextAlign.center,
                        ),
                      ),
                    ),
                  ),
              ],
            );
          },
        ),
        const SizedBox(height: 12),
        LayoutBuilder(
          builder: (context, constraints) {
            final glyph = MediaQuery.textScalerOf(context).scale(14);
            final columns = glyph > 23
                ? 1
                : glyph > 18 || constraints.maxWidth < 315
                ? 2
                : 3;
            final width = (constraints.maxWidth - (columns - 1) * 6) / columns;
            return Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (var i = 0; i < _wordCount; i++)
                  SizedBox(width: width, child: _wordField(i)),
              ],
            );
          },
        ),
        if (index != null && suggestions.isNotEmpty) ...[
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            children: [
              for (final word in suggestions)
                ActionChip(
                  label: Text(
                    word,
                    style: const TextStyle(fontFamily: 'GeistMono'),
                  ),
                  onPressed: _busy
                      ? null
                      : () {
                          _words[index].text = word;
                          _phraseChanged();
                          _nextWord(index);
                        },
                ),
            ],
          ),
        ],
        if (_inspection case final inspection?) ...[
          const SizedBox(height: 12),
          QuietNotice(
            inspection.valid
                ? 'Checksum looks right'
                : 'Check each word and its position.',
            tone: inspection.valid ? NoticeTone.success : NoticeTone.danger,
          ),
        ],
      ],
    );
  }

  void _nextWord(int index) {
    if (index + 1 < _wordCount) {
      _wordFocus[index + 1].requestFocus();
    } else {
      FocusScope.of(context).unfocus();
    }
  }

  Widget _wordField(int index) => Semantics(
    label: 'Word ${index + 1}',
    child: TextField(
      key: ValueKey('restore-word-$index'),
      controller: _words[index],
      focusNode: _wordFocus[index],
      enabled: !_busy,
      textInputAction: index + 1 < _wordCount
          ? TextInputAction.next
          : TextInputAction.done,
      onChanged: (_) => _phraseChanged(),
      onSubmitted: (_) => _nextWord(index),
      autocorrect: false,
      enableSuggestions: false,
      enableIMEPersonalizedLearning: false,
      autofillHints: null,
      enableInteractiveSelection: false,
      keyboardType: TextInputType.visiblePassword,
      textCapitalization: TextCapitalization.none,
      maxLength: 16,
      inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[a-zA-Z]'))],
      style: const TextStyle(fontFamily: 'GeistMono', fontSize: 14),
      decoration: InputDecoration(
        constraints: const BoxConstraints(minHeight: 44),
        fillColor: _words[index].text.isEmpty && _activeWord != index
            ? Theme.of(context).colorScheme.surfaceContainerHighest
            : Theme.of(context).colorScheme.surface,
        prefixIconConstraints: const BoxConstraints(
          minWidth: 26,
          minHeight: 44,
        ),
        prefixIcon: Center(
          widthFactor: 1,
          child: Text(
            '${index + 1}'.padLeft(2, '0'),
            style: const TextStyle(fontFamily: 'GeistMono', fontSize: 10),
          ),
        ),
        contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 12),
        counterText: '',
      ),
    ),
  );

  Widget _secretField(
    TextEditingController controller,
    String label, {
    bool obscure = false,
  }) => TextField(
    controller: controller,
    enabled: !_busy,
    obscureText: obscure,
    autocorrect: false,
    enableSuggestions: false,
    enableIMEPersonalizedLearning: false,
    autofillHints: null,
    enableInteractiveSelection: false,
    smartDashesType: SmartDashesType.disabled,
    smartQuotesType: SmartQuotesType.disabled,
    keyboardType: TextInputType.visiblePassword,
    textCapitalization: TextCapitalization.none,
    maxLength: 256,
    style: const TextStyle(fontFamily: 'GeistMono', fontSize: 14, height: 1.8),
    inputFormatters: [FilteringTextInputFormatter.deny(RegExp(r'[\r\n]'))],
    decoration: InputDecoration(
      labelText: label,
      alignLabelWithHint: true,
      counterText: '',
    ),
  );
}
