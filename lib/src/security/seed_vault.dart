import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';

class VaultStatus {
  const VaultStatus({
    required this.hasSigner,
    required this.ready,
    required this.protection,
    this.error,
    this.backupChecked = false,
    this.internetPermission = true,
    this.version,
    this.introSeen = false,
    this.screenLock,
    this.changeDetection = false,
    this.erasePending = false,
  });
  final bool hasSigner;
  final bool ready;
  final String protection;
  final String? error, version;
  final bool introSeen;
  final bool? screenLock;
  final bool backupChecked, internetPermission, erasePending;

  /// Whether the encrypted viewing-key file is stored, so unlocking loads the
  /// keys that label change. The keys themselves never reach Dart.
  final bool changeDetection;

  VaultStatus withChangeDetection(bool on) => VaultStatus(
    hasSigner: hasSigner,
    ready: ready,
    protection: protection,
    error: error,
    backupChecked: backupChecked,
    internetPermission: internetPermission,
    version: version,
    introSeen: introSeen,
    screenLock: screenLock,
    changeDetection: on,
    erasePending: erasePending,
  );
  String get protectionLabel => labelForProtection(protection);

  static String labelForProtection(String? protection) => switch (protection) {
    'strongbox' => 'StrongBox secure element',
    'tee' => 'Hardware-backed Android Keystore',
    _ => 'Protection unavailable',
  };
}

class BackupQuestion {
  const BackupQuestion({required this.index, required this.choices});
  final int index;
  final List<String> choices;
  factory BackupQuestion.fromMap(Map<dynamic, dynamic> data) => BackupQuestion(
    index: data['index'] as int,
    choices: List<String>.from(data['choices'] as List),
  );
}

class PhraseInspection {
  const PhraseInspection({required this.count, required this.valid, required this.suggestions});
  final int count;
  final bool valid;
  final List<String> suggestions;
}

class RecoveryDraft {
  const RecoveryDraft({
    required this.words,
    required this.challenge,
    required this.questions,
    this.protection,
  });
  final List<String> words;
  final List<int> challenge;
  final List<BackupQuestion> questions;
  final String? protection;
}

/// A signed Vizor batch: the request id, signature count and response QR parts.
class SignedBatchResult {
  const SignedBatchResult({
    required this.requestIdHex,
    required this.signatureCount,
    required this.urParts,
  });
  final String requestIdHex;
  final int signatureCount;
  final List<String> urParts;
}

/// Android discarded an export or signing result because Zigner left the
/// foreground after authorization. The session is locked.
class VaultInterrupted implements Exception {
  const VaultInterrupted(this.message);
  final String message;
  @override
  String toString() => message;
}

class VaultReplyTimeout implements Exception {
  const VaultReplyTimeout();
}

class _ReplyDeadline {
  final expired = Completer<Never>();
  Timer? _timer;

  void start(Duration duration) {
    _timer?.cancel();
    if (!expired.isCompleted) {
      _timer = Timer(duration, () => expired.completeError(const VaultReplyTimeout()));
    }
  }

  void cancel() => _timer?.cancel();
}

/// Native Android owns generation, encrypted storage and authenticated
/// unlocking. Export and signing run in Android and Rust: no seed, phrase or
/// passphrase byte ever reaches Dart for them.
class SeedVault {
  const SeedVault();
  static const channel = MethodChannel('org.zcash.zigner/seed_vault');
  // Session UI only; every native encrypt/decrypt still requires a fresh CryptoObject.
  static bool authenticationInProgress = false;
  static final authenticationCompleted = ValueNotifier<({int sequence, bool succeeded})>((
    sequence: 0,
    succeeded: false,
  ));

  /// Incremented when Android interrupts an export or signing operation; the
  /// vault gate locks the session on every change.
  static final sessionInterrupted = ValueNotifier<int>(0);
  static final _sessionEpoch = ValueNotifier<int>(0);
  static ValueListenable<int> get sessionEpoch => _sessionEpoch;
  static void endSession() => _sessionEpoch.value++;

  static int _sequence = 0;
  static int? _authReservation;
  static int? _activeToken;
  static _ReplyDeadline? _activeDeadline;
  static bool _handlerInstalled = false;
  static const _promptTimeout = Duration(seconds: 165);
  static const _replyTimeout = Duration(seconds: 15);
  static const _ownershipTimeout = Duration(seconds: 3);

  static void _ensureHandler() {
    if (_handlerInstalled) return;
    _handlerInstalled = true;
    channel.setMethodCallHandler((call) async {
      if (call.method == 'authorizationEnded') {
        final arguments = call.arguments;
        if (arguments is Map && arguments['opId'] is int && arguments['authorized'] is bool) {
          final token = arguments['opId'] as int;
          if (_activeToken == token) {
            _activeDeadline?.start(_replyTimeout);
            _authorizationEnded(token, arguments['authorized'] as bool);
          }
        }
      }
      return null;
    });
  }

  @visibleForTesting
  static void resetForTest() {
    _tail = null;
    _queueGeneration++;
    _pendingCalls = 0;
    _authReservation = null;
    _handlerInstalled = false;
    _activeToken = null;
    _activeDeadline?.cancel();
    _activeDeadline = null;
    _replyRecovery = null;
    _needsStatus = false;
    authenticationInProgress = false;
  }

  static void _authorizationEnded(int token, bool authorized) {
    if (_activeToken != token) return;
    _activeToken = null;
    authenticationInProgress = false;
    authenticationCompleted.value = (
      sequence: authenticationCompleted.value.sequence + 1,
      succeeded: authorized,
    );
  }

  static Future<T?> _authenticate<T>(String method, [Map<String, Object?>? arguments]) async {
    _ensureHandler();
    if (_authReservation != null) throw _busy();
    _sequence = (_sequence % 0x7fffffff) + 1;
    final token = _sequence;
    final session = _sessionEpoch.value;
    _authReservation = token;
    try {
      return await _serial(method, () {
        if (session != _sessionEpoch.value) {
          throw const VaultInterrupted('Zigner was locked. Unlock and try again.');
        }
        return _awaitAuthenticated<T>(method, token, arguments);
      }, opId: token);
    } finally {
      if (_authReservation == token) _authReservation = null;
    }
  }

  static Future<T?> _awaitAuthenticated<T>(
    String method,
    int token,
    Map<String, Object?>? arguments,
  ) async {
    final deadline = _ReplyDeadline()..start(_promptTimeout);
    _activeDeadline = deadline;
    _activeToken = token;
    authenticationInProgress = true;
    var succeeded = false;
    try {
      final result = await Future.any<T?>([
        channel.invokeMethod<T>(method, {...?arguments, 'opId': token}),
        deadline.expired.future,
      ]);
      succeeded = true;
      return result;
    } on PlatformException catch (e) {
      if (e.code == 'VAULT_INTERRUPTED') {
        sessionInterrupted.value++;
        throw VaultInterrupted(e.message ?? 'Zigner was locked because you left it.');
      }
      rethrow;
    } finally {
      deadline.cancel();
      if (identical(_activeDeadline, deadline)) _activeDeadline = null;
      _authorizationEnded(token, succeeded);
    }
  }

  static const _maxPendingCalls = 4;
  static int _pendingCalls = 0;
  static Future<void>? _tail;
  static int _queueGeneration = 0;
  static ({int id, int? opId})? _replyRecovery;
  static bool _needsStatus = false;
  static bool get needsStatusReconciliation => _replyRecovery != null || _needsStatus;
  static PlatformException _busy() => PlatformException(
    code: 'BUSY',
    message: 'Finish or cancel the current vault operation first.',
  );

  static Future<Map<String, dynamic>?> _recoverNativeReply(({int id, int? opId}) recovery) =>
      channel
          .invokeMapMethod<String, dynamic>('vaultOperationState', {
            'recoveryId': recovery.id,
            'opId': recovery.opId,
          })
          .timeout(_ownershipTimeout, onTimeout: () => throw _busy());

  static Future<void> _recoverAdmission(String method) async {
    final recovery = _replyRecovery;
    if (recovery != null) {
      final state = await _recoverNativeReply(recovery);
      if (state?['idle'] != true || state?['recoveredReply'] != recovery.id) throw _busy();
      _replyRecovery = null;
    }
    if (_needsStatus && method != 'status') {
      throw PlatformException(
        code: 'VAULT_STATUS_REQUIRED',
        message: 'Check the vault before trying again.',
      );
    }
  }

  static Future<T> _serial<T>(String method, Future<T> Function() action, {int? opId}) async {
    if (_pendingCalls >= _maxPendingCalls) throw _busy();
    _pendingCalls++;
    final generation = _queueGeneration;
    final previous = _tail;
    final slot = Completer<void>();
    _tail = slot.future;
    try {
      if (previous != null) await previous;
      if (generation != _queueGeneration) throw const VaultReplyTimeout();
      await _recoverAdmission(method);
      try {
        return await action();
      } on VaultReplyTimeout {
        _queueGeneration++;
        _pendingCalls = 0;
        final recovery = (id: _queueGeneration, opId: opId);
        _replyRecovery = recovery;
        _recoverNativeReply(recovery).ignore();
        if (method == 'save' || method == 'erase' || method == 'finishErase') {
          _needsStatus = true;
        }
        if (method != 'status') sessionInterrupted.value++;
        rethrow;
      }
    } finally {
      if (generation == _queueGeneration) _pendingCalls--;
      if (identical(_tail, slot.future)) _tail = null;
      slot.complete();
    }
  }

  static Future<T?> _invoke<T>(String method, [dynamic arguments]) => _serial(
    method,
    () => channel
        .invokeMethod<T>(method, arguments)
        .timeout(_replyTimeout, onTimeout: () => throw const VaultReplyTimeout()),
  );
  static Future<Map<String, dynamic>?> _map(
    String method, [
    Map<String, Object?>? arguments,
  ]) async => (await _invoke<Map<Object?, Object?>>(method, arguments))?.cast<String, dynamic>();
  static Future<Map<String, dynamic>?> _authMap(String method) async =>
      (await _authenticate<Map<Object?, Object?>>(method))?.cast<String, dynamic>();

  Future<String> appearance() async => await _invoke<String>('appearance') ?? 'system';
  Future<void> setAppearance(String mode) => _invoke<void>('setAppearance', {'mode': mode});

  Future<void> finishIntro() => _invoke<void>('finishIntro');

  Future<void> openQuickSettings() => _invoke<void>('openQuickSettings');

  Future<({bool airplane, bool online, bool wifi})?> connections() async {
    final data = await _map('connections');
    if (data == null) return null;
    return (
      airplane: data['airplane'] == true,
      online: data['online'] == true,
      wifi: data['wifi'] == true,
    );
  }

  Future<VaultStatus> status() async {
    final data = await _map('status');
    if (data == null || data['hasSigner'] is! bool || data['ready'] is! bool) {
      throw StateError('Android seed protection is unavailable.');
    }
    final status = VaultStatus(
      hasSigner: data['hasSigner'] as bool,
      ready: data['ready'] as bool,
      protection: data['protection'] as String? ?? 'unavailable',
      error: data['error'] as String?,
      backupChecked: data['backupChecked'] == true,
      internetPermission: data['internetPermission'] != false,
      version: data['version'] as String?,
      introSeen: data['introSeen'] == true,
      screenLock: data['screenLock'] as bool?,
      changeDetection: data['changeDetection'] == true,
      erasePending: data['erasePending'] == true,
    );
    _needsStatus = false;
    return status;
  }

  Future<RecoveryDraft> generate({String passphrase = ''}) async {
    final data = await _map('generate', {'passphrase': passphrase});
    return RecoveryDraft(
      words: List<String>.from(data!['words'] as List),
      challenge: List<int>.from(data['challenge'] as List),
      questions: (data['questions'] as List).map((q) => BackupQuestion.fromMap(q as Map)).toList(),
      protection: data['protection'] as String?,
    );
  }

  Future<void> prepareImport(String mnemonic, {String passphrase = ''}) async {
    await prepareImportWithProtection(mnemonic, passphrase: passphrase);
  }

  Future<String?> prepareImportWithProtection(String mnemonic, {String passphrase = ''}) async {
    final data = await _map('prepareImport', {'mnemonic': mnemonic, 'passphrase': passphrase});
    return data?['protection'] as String?;
  }

  Future<void> confirmBackup(List<String> answers) =>
      _invoke<void>('confirmBackup', {'answers': answers});

  /// Saves the signer. Returns whether change detection can be turned on now
  /// with [sealViewKeys]; false if this phone cannot hold its key.
  Future<bool> save() async => (await saveWithProtection()).pending;

  Future<({bool pending, String? protection})> saveWithProtection() async {
    final data = await _authMap('save');
    return (
      pending: data?['changeDetection'] == 'pending',
      protection: data?['protection'] as String?,
    );
  }

  /// Unlocks the session. Returns whether Android loaded the viewing keys.
  Future<bool> unlock() async => (await _authMap('unlock'))?['changeDetection'] == true;

  /// Seals the pending viewing keys with fresh authentication.
  Future<void> sealViewKeys() async {
    await _authenticate<void>('sealViewKeys');
  }

  /// Derives the viewing keys for repair. Finish with [sealViewKeys].
  Future<void> prepareViewKeys() async {
    await _authenticate<Object?>('prepareViewKeys');
  }

  Future<void> erase(String confirmation) async {
    await _authenticate<void>('erase', {'confirmation': confirmation});
  }

  Future<void> finishErase() => _invoke<void>('finishErase');
  Future<void> openSecuritySettings() => _invoke<void>('openSecuritySettings');
  Future<void> restartBackupCheck() => _invoke<void>('restartBackupCheck');
  Future<void> skipBackupCheckForDebug() {
    if (!kDebugMode) {
      throw StateError('Skipping the backup check requires a debug build.');
    }
    return _invoke<void>('skipBackupCheckForDebug');
  }

  Future<({bool correct, bool complete})> checkBackupWord(int question, String word) async {
    final data = await _map('checkBackupWord', {'question': question, 'word': word});
    return (correct: data?['correct'] == true, complete: data?['complete'] == true);
  }

  Future<List<BackupQuestion>> practiceBackup() async {
    final data = await _authMap('practiceBackup');
    return (data!['questions'] as List).map((q) => BackupQuestion.fromMap(q as Map)).toList();
  }

  Future<PhraseInspection> inspectPhrase(String mnemonic) async {
    final data = await _map('inspectPhrase', {'mnemonic': mnemonic});
    return PhraseInspection(
      count: data!['count'] as int,
      valid: data['valid'] == true,
      suggestions: List<String>.from(data['suggestions'] as List),
    );
  }

  Future<void> discardDraft() => _invoke<void>('discardDraft');

  /// The viewing-key export QR parts. Android decrypts the vault and Rust
  /// derives the key; only the QR text comes back.
  Future<List<String>> exportAccount() async {
    final parts = await _authenticate<List<Object?>>('exportAccount');
    return List<String>.from(parts!);
  }

  /// Signs exactly the reviewed request: [requestDigest] is the review's
  /// digest, and Rust refuses to sign bytes with a different digest.
  /// [reviewDigest] commits to the labels shown; Rust refuses to sign unless
  /// the seed's own keys give the same labels.
  Future<SignedBatchResult> signBatch(
    Uint8List cbor,
    String requestDigest,
    String reviewDigest,
  ) async {
    final data = await _authenticate<Map<Object?, Object?>>('signBatch', {
      'cbor': cbor,
      'requestDigest': requestDigest,
      'reviewDigest': reviewDigest,
    });
    return SignedBatchResult(
      requestIdHex: data!['requestIdHex'] as String,
      signatureCount: data['signatureCount'] as int,
      urParts: List<String>.from(data['urParts'] as List),
    );
  }
}

/// The message Android sends when the labels shown at review were not this
/// signer's (`E_REVIEW`). The review was wrong, so the screen must not return to it.
const reviewLabelsRefused =
    'Your signer could not confirm the change labels you reviewed. Nothing was signed. '
    'Change detection has been turned off until you turn it on again from a review.';

/// Android's reply when a change-detection seal finds no pending keys.
const sealExpired = 'This step expired. You can turn on change detection later from a review.';

String vaultErrorMessage(Object error) => switch (error) {
  VaultInterrupted(:final message) => message,
  VaultReplyTimeout() => 'Android did not finish responding. Check the vault and try again.',
  PlatformException(:final message) => message ?? 'Android seed protection is unavailable.',
  MissingPluginException() => 'Seed protection requires the Android app on a supported device.',
  _ => 'Could not complete the operation. Your stored signer has not been replaced.',
};
