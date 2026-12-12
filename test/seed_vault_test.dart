import 'dart:async';
import 'dart:typed_data';

import 'package:airgapped_zcash_signer/src/screens/home_screen.dart';
import 'package:airgapped_zcash_signer/src/security/seed_vault.dart';
import 'package:airgapped_zcash_signer/src/security/vault_gate.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const codec = StandardMethodCodec();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<MethodCall> calls;
  late Future<Object?> Function(MethodCall call) handler;

  /// Delivers Kotlin's `authorizationEnded` signal to Dart.
  Future<void> authorizationEnded(int opId, bool authorized) => messenger.handlePlatformMessage(
    SeedVault.channel.name,
    codec.encodeMethodCall(
      MethodCall('authorizationEnded', {'opId': opId, 'authorized': authorized}),
    ),
    (_) {},
  );

  setUp(() {
    SeedVault.resetForTest();
    calls = [];
    handler = (call) async => null;
    messenger.setMockMethodCallHandler(SeedVault.channel, (call) {
      calls.add(call);
      return handler(call);
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(SeedVault.channel, null));

  test('export and signing return only QR text and signatures, never raw bytes', () async {
    handler = (call) async => switch (call.method) {
      'exportAccount' => ['UR:ZCASH-ACCOUNTS/1-1/AB'],
      'signBatch' => {
        'requestIdHex': 'ab',
        'signatureCount': 2,
        'urParts': ['UR:ZCASH-BATCH-SIG-RESULT/1-1/CD'],
      },
      _ => null,
    };
    final parts = await const SeedVault().exportAccount();
    expect(parts, ['UR:ZCASH-ACCOUNTS/1-1/AB']);
    final cbor = Uint8List.fromList([1, 2, 3]);
    final signed = await const SeedVault().signBatch(cbor, 'f' * 64, 'e' * 64);
    expect(signed.requestIdHex, 'ab');
    expect(signed.signatureCount, 2);
    expect(signed.urParts, ['UR:ZCASH-BATCH-SIG-RESULT/1-1/CD']);
    final sign = calls.last;
    expect(sign.method, 'signBatch');
    expect(sign.arguments['cbor'], cbor);
    expect(sign.arguments['requestDigest'], 'f' * 64);
    expect(sign.arguments['reviewDigest'], 'e' * 64);
    expect(sign.arguments['opId'], isA<int>());
    expect(calls.map((c) => c.method), isNot(contains('readSeed')));
  });

  test('no SeedVault method returns raw bytes', () async {
    // Well-formed replies for every method Dart can call.
    handler = (call) async => switch (call.method) {
      'status' => {'hasSigner': true, 'ready': true, 'protection': 'StrongBox'},
      'generate' => {
        'words': ['abandon', 'about'],
        'challenge': [0, 1, 2],
        'questions': [
          {
            'index': 0,
            'choices': ['abandon', 'ability'],
          },
        ],
      },
      'checkBackupWord' => {'correct': true, 'complete': false},
      'practiceBackup' => {
        'questions': [
          {
            'index': 3,
            'choices': ['abandon', 'ability'],
          },
        ],
      },
      'inspectPhrase' => {
        'count': 12,
        'valid': true,
        'suggestions': ['about'],
      },
      'exportAccount' => ['UR:ZCASH-ACCOUNTS/1-1/AB'],
      'signBatch' => {
        'requestIdHex': 'ab',
        'signatureCount': 1,
        'urParts': ['UR:ZCASH-BATCH-SIG-RESULT/1-1/CD'],
      },
      _ => null,
    };
    const vault = SeedVault();
    // These are typed `Future<void>`: Dart callers cannot read a reply.
    await vault.prepareImport('abandon about');
    await vault.confirmBackup(['a', 'b', 'c']);
    await vault.save();
    await vault.unlock();
    await vault.erase('erase');
    await vault.restartBackupCheck();
    await vault.discardDraft();
    final results = <String, Object?>{
      'status': await vault.status(),
      'generate': await vault.generate(),
      'checkBackupWord': await vault.checkBackupWord(0, 'abandon'),
      'practiceBackup': await vault.practiceBackup(),
      'inspectPhrase': await vault.inspectPhrase('abandon'),
      'exportAccount': await vault.exportAccount(),
      'signBatch': await vault.signBatch(Uint8List(1), 'f' * 64, 'e' * 64),
    };
    bool holdsBytes(Object? value) => switch (value) {
      TypedData() => true,
      RecoveryDraft(:final words, :final challenge, :final questions) =>
        holdsBytes(words) || holdsBytes(challenge) || holdsBytes(questions),
      BackupQuestion(:final choices) => holdsBytes(choices),
      PhraseInspection(:final suggestions) => holdsBytes(suggestions),
      SignedBatchResult(:final urParts) => holdsBytes(urParts),
      Iterable() => value.any(holdsBytes),
      Map() => value.values.any(holdsBytes),
      _ => false,
    };
    for (final MapEntry(:key, :value) in results.entries) {
      expect(holdsBytes(value), isFalse, reason: key);
    }

    // A reply that carried bytes where text belongs is refused, not passed on.
    final bytes = Uint8List.fromList(List.filled(64, 7));
    handler = (call) async => switch (call.method) {
      'exportAccount' => bytes,
      'signBatch' => {'requestIdHex': 'ab', 'signatureCount': 1, 'urParts': bytes},
      'practiceBackup' => {
        'questions': [
          {'index': 0, 'choices': bytes},
        ],
      },
      _ => null,
    };
    await expectLater(vault.exportAccount(), throwsA(isA<TypeError>()));
    await expectLater(vault.signBatch(Uint8List(1), 'f' * 64, 'e' * 64), throwsA(isA<TypeError>()));
    await expectLater(vault.practiceBackup(), throwsA(isA<TypeError>()));
  });

  test('change detection replies carry only flags', () async {
    const vault = SeedVault();
    handler = (call) async => switch (call.method) {
      'save' => {'changeDetection': 'pending'},
      'unlock' => {'changeDetection': true},
      'status' => {'hasSigner': true, 'ready': true, 'protection': 'tee', 'changeDetection': true},
      _ => null,
    };
    expect(await vault.save(), isTrue);
    expect(await vault.unlock(), isTrue);
    expect((await vault.status()).changeDetection, isTrue);
    handler = (call) async => switch (call.method) {
      'save' => {'changeDetection': 'unavailable'},
      'unlock' => {'changeDetection': false},
      'status' => {'hasSigner': true, 'ready': true, 'protection': 'tee'},
      _ => null,
    };
    expect(await vault.save(), isFalse);
    expect(await vault.unlock(), isFalse);
    expect((await vault.status()).changeDetection, isFalse);
    await vault.sealViewKeys();
    await vault.prepareViewKeys();
    final repair = calls.where((c) => c.method == 'sealViewKeys' || c.method == 'prepareViewKeys');
    expect(repair, hasLength(2));
    for (final call in repair) {
      expect((call.arguments as Map).keys, ['opId']);
    }
  });

  test('overlapping authentication keeps the first request and rejects the second', () async {
    final reply = Completer<Object?>();
    handler = (call) => reply.future;
    const vault = SeedVault();
    final unlock = vault.unlock();
    await expectLater(
      vault.exportAccount(),
      throwsA(isA<PlatformException>().having((error) => error.code, 'code', 'BUSY')),
    );
    final token = calls.single.arguments['opId'] as int;
    await authorizationEnded(token, true);
    expect(SeedVault.authenticationInProgress, false);
    await expectLater(vault.erase('erase'), throwsA(isA<PlatformException>()));
    reply.complete({'changeDetection': true});
    expect(await unlock, true);
    expect(calls.map((call) => call.method), ['unlock']);
  });

  test('the vault channel has a bounded queue and accepts a fresh call after draining', () async {
    final reply = Completer<Object?>();
    handler = (call) => reply.future;
    const vault = SeedVault();
    final pending = List.generate(4, (_) => vault.discardDraft());
    await expectLater(
      vault.discardDraft(),
      throwsA(isA<PlatformException>().having((error) => error.code, 'code', 'BUSY')),
    );
    reply.complete(null);
    await Future.wait(pending);
    await vault.discardDraft();
    expect(calls, hasLength(5));
  });

  test('a stale authorizationEnded signal changes nothing', () async {
    final reply = Completer<Object?>();
    handler = (call) => reply.future;
    final unlocking = const SeedVault().unlock();
    await Future<void>.delayed(Duration.zero);
    final opId = calls.single.arguments['opId'] as int;
    expect(SeedVault.authenticationInProgress, true);
    await authorizationEnded(opId + 100, true);
    expect(SeedVault.authenticationInProgress, true);
    await authorizationEnded(opId, true);
    expect(SeedVault.authenticationInProgress, false);
    final completions = SeedVault.authenticationCompleted.value.sequence;
    reply.complete(null);
    await unlocking;
    // The reply after the signal does not publish a second completion.
    expect(SeedVault.authenticationCompleted.value.sequence, completions);
  });

  test('VAULT_INTERRUPTED becomes VaultInterrupted and signals the session', () async {
    handler = (call) async => throw PlatformException(
      code: 'VAULT_INTERRUPTED',
      message: 'Zigner was locked because you left it.',
    );
    final before = SeedVault.sessionInterrupted.value;
    await expectLater(const SeedVault().exportAccount(), throwsA(isA<VaultInterrupted>()));
    expect(SeedVault.sessionInterrupted.value, before + 1);
    expect(SeedVault.authenticationInProgress, false);
  });

  group('vault gate', () {
    late int wipes;
    setUp(() {
      wipes = 0;
      wipeReviewSession = () => wipes++;
    });

    Future<void> unlockedGate(WidgetTester tester, {bool changeDetection = false}) async {
      handler = (call) async => switch (call.method) {
        'status' => {
          'hasSigner': true,
          'ready': true,
          'protection': 'tee',
          'changeDetection': true,
        },
        'unlock' => {'changeDetection': changeDetection},
        _ => null,
      };
      await tester.pumpWidget(const MaterialApp(home: VaultGate()));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Unlock to open signer'));
      await tester.pumpAndSettle();
      expect(find.byType(HomeScreen), findsOneWidget);
    }

    void lifecycle(WidgetTester tester, AppLifecycleState state) =>
        tester.binding.handleAppLifecycleStateChanged(state);

    void background(WidgetTester tester) {
      lifecycle(tester, AppLifecycleState.inactive);
      lifecycle(tester, AppLifecycleState.hidden);
      lifecycle(tester, AppLifecycleState.paused);
    }

    void resume(WidgetTester tester) {
      lifecycle(tester, AppLifecycleState.hidden);
      lifecycle(tester, AppLifecycleState.inactive);
      lifecycle(tester, AppLifecycleState.resumed);
    }

    /// Starts an export whose reply never arrives, and returns its opId.
    Future<int> pendingExport(WidgetTester tester) async {
      handler = (call) =>
          call.method == 'exportAccount' ? Completer<Object?>().future : Future.value(null);
      const SeedVault().exportAccount().ignore();
      await tester.pump();
      return calls.lastWhere((c) => c.method == 'exportAccount').arguments['opId'] as int;
    }

    testWidgets('authorizationEnded(true), a lost reply, then pause locks', (tester) async {
      await unlockedGate(tester);
      final opId = await pendingExport(tester);
      await authorizationEnded(opId, true);
      background(tester);
      resume(tester); // Frames are drawn again only after resuming.
      await tester.pumpAndSettle();
      expect(find.text('Unlock to open signer'), findsOneWidget);
    });

    testWidgets('pause during the prompt, then authorizationEnded(true), keeps the session', (
      tester,
    ) async {
      await unlockedGate(tester);
      final opId = await pendingExport(tester);
      background(tester);
      await tester.pump();
      resume(tester);
      await authorizationEnded(opId, true);
      await tester.pumpAndSettle();
      expect(find.byType(HomeScreen), findsOneWidget);
    });

    testWidgets('pause during the prompt, then authorizationEnded(false), locks', (tester) async {
      await unlockedGate(tester);
      final opId = await pendingExport(tester);
      background(tester);
      await tester.pump();
      resume(tester);
      await authorizationEnded(opId, false);
      await tester.pumpAndSettle();
      expect(find.text('Unlock to open signer'), findsOneWidget);
    });

    testWidgets('VAULT_INTERRUPTED locks even without a pause', (tester) async {
      await unlockedGate(tester);
      handler = (call) async => call.method == 'exportAccount'
          ? throw PlatformException(code: 'VAULT_INTERRUPTED', message: 'x')
          : null;
      await expectLater(const SeedVault().exportAccount(), throwsA(isA<VaultInterrupted>()));
      await tester.pumpAndSettle();
      expect(find.text('Unlock to open signer'), findsOneWidget);
    });

    testWidgets('locking wipes the session keys first', (tester) async {
      await unlockedGate(tester, changeDetection: true);
      expect(wipes, 0);
      background(tester);
      resume(tester);
      await tester.pumpAndSettle();
      expect(find.text('Unlock to open signer'), findsOneWidget);
      expect(wipes, 1);
    });

    testWidgets('home shows no change detection chip', (tester) async {
      await unlockedGate(tester, changeDetection: true);
      expect(find.textContaining('Change detection'), findsNothing);
    });
  });
}
