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
  });
  final bool hasSigner;
  final bool ready;
  final String protection;
  final String? error, version;
  final bool introSeen;
  final bool? screenLock;
  final bool backupChecked, internetPermission;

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
  );
  String get protectionLabel => switch (protection) {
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
  const PhraseInspection({
    required this.count,
    required this.valid,
    required this.suggestions,
  });
  final int count;
  final bool valid;
  final List<String> suggestions;
}

class RecoveryDraft {
  const RecoveryDraft({
    required this.words,
    required this.challenge,
    required this.questions,
  });
  final List<String> words;
  final List<int> challenge;
  final List<BackupQuestion> questions;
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

/// Native Android owns generation, encrypted storage and authenticated
/// unlocking. Export and signing run in Android and Rust: no seed, phrase or
/// passphrase byte ever reaches Dart for them.
class SeedVault {
  const SeedVault();
  static const channel = MethodChannel('org.zcash.zigner/seed_vault');
  // Session UI only; every native encrypt/decrypt still requires a fresh CryptoObject.
  static bool authenticationInProgress = false;
  static final authenticationCompleted =
      ValueNotifier<({int sequence, bool succeeded})>((
        sequence: 0,
        succeeded: false,
      ));

  /// Incremented when Android interrupts an export or signing operation; the
  /// vault gate locks the session on every change.
  static final sessionInterrupted = ValueNotifier<int>(0);

  static int _sequence = 0;
  static int? _activeToken;
  static bool _handlerInstalled = false;

  /// Android reports when the system prompt interval ends
  /// (`authorizationEnded`), so a lost reply can never keep the session
  /// unlocked across a background.
  static void _ensureHandler() {
    if (_handlerInstalled) return;
    _handlerInstalled = true;
    channel.setMethodCallHandler((call) async {
      if (call.method != 'authorizationEnded') return null;
      final arguments = call.arguments as Map<dynamic, dynamic>;
      _authorizationEnded(
        arguments['opId'] as int,
        arguments['authorized'] == true,
      );
      return null;
    });
  }

  @visibleForTesting
  static void resetForTest() {
    _tail = null;
    _handlerInstalled = false;
    _activeToken = null;
    authenticationInProgress = false;
  }

  /// Ends the prompt interval of [token] once: on Android's signal or on the
  /// reply, whichever comes first. Stale tokens are ignored.
  static void _authorizationEnded(int token, bool authorized) {
    if (_activeToken != token) return;
    _activeToken = null;
    authenticationInProgress = false;
    authenticationCompleted.value = (
      sequence: authenticationCompleted.value.sequence + 1,
      succeeded: authorized,
    );
  }

  static Future<T> _authenticate<T>(Future<T> Function(int opId) action) async {
    _ensureHandler();
    final token = ++_sequence;
    _activeToken = token;
    authenticationInProgress = true;
    var succeeded = false;
    try {
      final result = await action(token);
      succeeded = true;
      return result;
    } on PlatformException catch (e) {
      if (e.code == 'VAULT_INTERRUPTED') {
        sessionInterrupted.value++;
        throw VaultInterrupted(
          e.message ?? 'Zigner was locked because you left it.',
        );
      }
      rethrow;
    } finally {
      _authorizationEnded(token, succeeded);
    }
  }

  // Route disposal and device-status refresh can overlap. Serialize channel calls
  // so an idle-draft cleanup cannot collide with a CryptoObject operation.
  static Future<void>? _tail;
  static Future<T> _serial<T>(Future<T> Function() action) {
    final previous = _tail;
    final result = previous == null ? action() : previous.then((_) => action());
    final settled = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    _tail = settled;
    settled.then((_) {
      if (identical(_tail, settled)) _tail = null;
    });
    return result;
  }

  static Future<T?> _invoke<T>(String method, [dynamic arguments]) =>
      _serial(() => channel.invokeMethod<T>(method, arguments));
  static Future<Map<String, dynamic>?> _map(
    String method, [
    dynamic arguments,
  ]) => _serial(
    () => channel.invokeMapMethod<String, dynamic>(method, arguments),
  );

  Future<String> appearance() async =>
      await _invoke<String>('appearance') ?? 'system';
  Future<void> setAppearance(String mode) =>
      _invoke<void>('setAppearance', {'mode': mode});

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
    if (data == null) {
      throw StateError('Android seed protection is unavailable.');
    }
    return VaultStatus(
      hasSigner: data['hasSigner'] == true,
      ready: data['ready'] == true,
      protection: data['protection'] as String? ?? 'unavailable',
      error: data['error'] as String?,
      backupChecked: data['backupChecked'] == true,
      internetPermission: data['internetPermission'] != false,
      version: data['version'] as String?,
      introSeen: data['introSeen'] == true,
      screenLock: data['screenLock'] as bool?,
      changeDetection: data['changeDetection'] == true,
    );
  }

  Future<RecoveryDraft> generate({String passphrase = ''}) async {
    final data = await _map('generate', {'passphrase': passphrase});
    return RecoveryDraft(
      words: List<String>.from(data!['words'] as List),
      challenge: List<int>.from(data['challenge'] as List),
      questions: (data['questions'] as List)
          .map((q) => BackupQuestion.fromMap(q as Map))
          .toList(),
    );
  }

  Future<void> prepareImport(String mnemonic, {String passphrase = ''}) =>
      _invoke<void>('prepareImport', {
        'mnemonic': mnemonic,
        'passphrase': passphrase,
      });
  Future<void> confirmBackup(List<String> answers) =>
      _invoke<void>('confirmBackup', {'answers': answers});

  /// Saves the signer. Returns whether change detection can be turned on now
  /// with [sealViewKeys]; false if this phone cannot hold its key.
  Future<bool> save() => _authenticate((opId) async {
    final data = await _map('save', {'opId': opId});
    return data?['changeDetection'] == 'pending';
  });

  /// Unlocks the session. Returns whether change detection is on: Android
  /// then decrypted only the viewing-key file, never the seed.
  Future<bool> unlock() => _authenticate((opId) async {
    final data = await _map('unlock', {'opId': opId});
    return data?['changeDetection'] == true;
  });

  /// Seals the viewing keys derived by [save] or [prepareViewKeys] under
  /// their own hardware key (one prompt), and labels reviews from now on.
  Future<void> sealViewKeys() =>
      _authenticate((opId) => _invoke<void>('sealViewKeys', {'opId': opId}));

  /// Repair, first step: decrypts the signer (one prompt) to derive the
  /// viewing keys again. Finish with [sealViewKeys].
  Future<void> prepareViewKeys() => _authenticate(
    (opId) => _invoke<Object?>('prepareViewKeys', {'opId': opId}),
  );
  Future<void> erase(String confirmation) => _authenticate(
    (opId) =>
        _invoke<void>('erase', {'confirmation': confirmation, 'opId': opId}),
  );
  Future<void> openSecuritySettings() => _invoke<void>('openSecuritySettings');
  Future<void> restartBackupCheck() => _invoke<void>('restartBackupCheck');
  Future<void> skipBackupCheckForDebug() {
    if (!kDebugMode) {
      throw StateError('Skipping the backup check requires a debug build.');
    }
    return _invoke<void>('skipBackupCheckForDebug');
  }

  Future<({bool correct, bool complete})> checkBackupWord(
    int question,
    String word,
  ) async {
    final data = await _map('checkBackupWord', {
      'question': question,
      'word': word,
    });
    return (
      correct: data?['correct'] == true,
      complete: data?['complete'] == true,
    );
  }

  Future<List<BackupQuestion>> practiceBackup() => _authenticate((opId) async {
    final data = await _map('practiceBackup', {'opId': opId});
    return (data!['questions'] as List)
        .map((q) => BackupQuestion.fromMap(q as Map))
        .toList();
  });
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
  Future<List<String>> exportAccount() => _authenticate((opId) async {
    final parts = await _invoke<List<Object?>>('exportAccount', {'opId': opId});
    return List<String>.from(parts!);
  });

  /// Signs exactly the reviewed request: [requestDigest] is the review's
  /// digest, and Rust refuses to sign bytes with a different digest.
  /// [reviewDigest] commits to the labels shown; Rust refuses to sign unless
  /// the seed's own keys give the same labels.
  Future<SignedBatchResult> signBatch(
    Uint8List cbor,
    String requestDigest,
    String reviewDigest,
  ) => _authenticate((opId) async {
    final data = await _map('signBatch', {
      'cbor': cbor,
      'requestDigest': requestDigest,
      'reviewDigest': reviewDigest,
      'opId': opId,
    });
    return SignedBatchResult(
      requestIdHex: data!['requestIdHex'] as String,
      signatureCount: data['signatureCount'] as int,
      urParts: List<String>.from(data['urParts'] as List),
    );
  });
}

/// The message Android sends when the labels shown at review were not this
/// signer's (`E_REVIEW`). The review was wrong, so the screen must not return to it.
const reviewLabelsRefused =
    'Your signer could not confirm the change labels you reviewed. Nothing was signed. '
    'Change detection has been turned off until you turn it on again from a review.';

/// Android's reply when a change-detection seal finds no pending keys.
const sealExpired =
    'This step expired. You can turn on change detection later from a review.';

String vaultErrorMessage(Object error) => switch (error) {
  VaultInterrupted(:final message) => message,
  PlatformException(:final message) =>
    message ?? 'Android seed protection is unavailable.',
  MissingPluginException() =>
    'Seed protection requires the Android app on a supported device.',
  _ => 'Could not complete the operation. Your stored signer has not been replaced.',
};
