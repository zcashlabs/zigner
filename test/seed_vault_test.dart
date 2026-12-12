import 'dart:async';
import 'dart:typed_data';

import 'package:airgapped_zcash_signer/src/app.dart';
import 'package:airgapped_zcash_signer/src/screens/home_screen.dart';
import 'package:airgapped_zcash_signer/src/screens/settings_screen.dart';
import 'package:airgapped_zcash_signer/src/widgets/animated_ur_qr.dart';
import 'package:airgapped_zcash_signer/src/security/seed_vault.dart';
import 'package:airgapped_zcash_signer/src/security/vault_gate.dart';
import 'package:airgapped_zcash_signer/src/security/vault_route.dart';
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

  for (final method in ['save', 'erase']) {
    testWidgets('lost $method response requires committed status before retry', (tester) async {
      final lost = Completer<Object?>();
      const vault = SeedVault();
      final hasSigner = method == 'save';
      var completeStatus = false;
      handler = (call) async => switch (call.method) {
        'vaultOperationState' => {'idle': true, 'recoveredReply': call.arguments['recoveryId']},
        'status' => {
          if (completeStatus) 'hasSigner': hasSigner,
          'ready': true,
          'protection': 'tee',
        },
        _ => await lost.future,
      };
      Future<Object?> mutate() async {
        if (hasSigner) return vault.save();
        await vault.erase('erase');
        return null;
      }

      final timed = expectLater(mutate(), throwsA(isA<VaultReplyTimeout>()));
      await tester.pump();
      final opId = calls.single.arguments['opId'] as int;
      await authorizationEnded(opId, true);
      await tester.pump(const Duration(seconds: 16));
      await timed;
      expect(SeedVault.needsStatusReconciliation, isTrue);
      await expectLater(vault.status(), throwsStateError);
      await expectLater(
        mutate(),
        throwsA(isA<PlatformException>().having((e) => e.code, 'code', 'VAULT_STATUS_REQUIRED')),
      );
      expect(calls.where((call) => call.method == method), hasLength(1));
      completeStatus = true;
      expect((await vault.status()).hasSigner, hasSigner);
      expect(SeedVault.needsStatusReconciliation, isFalse);
      lost.complete(null);
      await tester.pump();
    });
  }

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
      await tester.tap(find.text('Unlock'));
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

    const signer = {'hasSigner': true, 'ready': true, 'protection': 'tee'};

    Future<int> pendingExport(WidgetTester tester, Completer<Object?> reply) async {
      handler = (call) async => call.method == 'exportAccount' ? await reply.future : signer;
      const SeedVault().exportAccount().ignore();
      await tester.pump();
      return calls.lastWhere((c) => c.method == 'exportAccount').arguments['opId'] as int;
    }

    testWidgets('lost reply drains, waits for the native owner and permits a fresh unlock', (
      tester,
    ) async {
      await unlockedGate(tester);
      final lost = Completer<Object?>();
      final fresh = Completer<Object?>();
      final opId = await pendingExport(tester, lost);
      var idle = false;
      handler = (call) async => switch (call.method) {
        'vaultOperationState' => {
          'idle': idle,
          'opId': idle ? null : opId,
          'recoveredReply': idle ? call.arguments['recoveryId'] : 0,
        },
        'status' => signer,
        'unlock' => await fresh.future,
        _ => null,
      };
      await authorizationEnded(opId, true);
      background(tester);
      resume(tester);
      await tester.pump(const Duration(seconds: 16));
      await tester.pumpAndSettle();
      expect(find.byType(HomeScreen), findsNothing);
      expect(find.text('Try again'), findsOneWidget);
      expect(calls.where((call) => call.method == 'status'), hasLength(1));
      final recovery = calls.firstWhere((call) => call.method == 'vaultOperationState');
      expect(recovery.arguments['opId'], opId);

      idle = true;
      await tester.tap(find.text('Try again'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Unlock'));
      await tester.pump();
      expect(SeedVault.authenticationInProgress, isTrue);
      lost.complete(['UR:ZCASH-ACCOUNTS/1-1/AB']);
      await tester.pump();
      expect(SeedVault.authenticationInProgress, isTrue);
      await expectLater(
        const SeedVault().exportAccount(),
        throwsA(isA<PlatformException>().having((e) => e.code, 'code', 'BUSY')),
      );
      expect(find.byType(AnimatedUrQr), findsNothing);
      fresh.complete({'changeDetection': true});
      await tester.pumpAndSettle();
      expect(find.byType(HomeScreen), findsOneWidget);
      expect((await const SeedVault().status()).hasSigner, isTrue);
    });

    testWidgets('pause during the prompt, then authorizationEnded(true), keeps the session', (
      tester,
    ) async {
      await unlockedGate(tester);
      final reply = Completer<Object?>();
      final opId = await pendingExport(tester, reply);
      background(tester);
      await tester.pump();
      resume(tester);
      await authorizationEnded(opId, true);
      reply.complete(['UR:ZCASH-ACCOUNTS/1-1/AB']);
      await tester.pumpAndSettle();
      expect(find.byType(HomeScreen), findsOneWidget);
    });

    testWidgets('pause during the prompt, then authorizationEnded(false), locks', (tester) async {
      await unlockedGate(tester);
      final reply = Completer<Object?>();
      final opId = await pendingExport(tester, reply);
      background(tester);
      await tester.pump();
      resume(tester);
      await authorizationEnded(opId, false);
      reply.completeError(PlatformException(code: 'AUTH_CANCELLED'));
      await tester.pumpAndSettle();
      expect(find.text('Unlock'), findsOneWidget);
    });

    testWidgets('VAULT_INTERRUPTED locks even without a pause', (tester) async {
      await unlockedGate(tester);
      handler = (call) async => call.method == 'exportAccount'
          ? throw PlatformException(code: 'VAULT_INTERRUPTED', message: 'x')
          : signer;
      await expectLater(const SeedVault().exportAccount(), throwsA(isA<VaultInterrupted>()));
      await tester.pumpAndSettle();
      expect(find.text('Unlock'), findsOneWidget);
    });

    testWidgets('locking wipes the session keys first', (tester) async {
      await unlockedGate(tester, changeDetection: true);
      expect(wipes, 0);
      background(tester);
      resume(tester);
      await tester.pumpAndSettle();
      expect(find.text('Unlock'), findsOneWidget);
      expect(wipes, 1);
    });

    Future<void> tapText(WidgetTester tester, String text) async {
      final target = find.text(text);
      await tester.ensureVisible(target);
      await tester.tap(target);
      await tester.pumpAndSettle();
    }

    Future<void> importSigner(WidgetTester tester) async {
      resume(tester);
      await tester.pumpWidget(const SignerApp());
      await tester.pumpAndSettle();
      await tapText(tester, 'Skip intro');
      expect(find.text('StrongBox secure element'), findsOneWidget);
      await tapText(tester, 'Continue');
      await tapText(tester, 'I already have recovery words');
      await tapText(tester, '12 words');
      for (var i = 0; i < 12; i++) {
        final field = find.byKey(ValueKey('restore-word-$i'));
        await tester.ensureVisible(field);
        await tester.enterText(field, i == 11 ? 'about' : 'abandon');
      }
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpAndSettle();
      await tapText(tester, 'Continue');
      await tapText(tester, 'Continue');
      await tapText(tester, 'Continue');
      expect(find.text('Hardware-backed Android Keystore'), findsOneWidget);
      await tester.tap(find.text('Lock with fingerprint or PIN'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      await tester.ensureVisible(find.text('Show account code'));
    }

    const emptyVault = {'hasSigner': false, 'ready': true, 'protection': 'strongbox'};
    const phraseInspection = {'count': 12, 'valid': true, 'suggestions': <String>[]};

    for (final lateReply in [false, true]) {
      testWidgets('setup export relocks on escape from foreground (late reply: $lateReply)', (
        tester,
      ) async {
        var saved = false;
        var exports = 0;
        final reply = Completer<Object?>();
        handler = (call) async => switch (call.method) {
          'status' => saved ? signer : emptyVault,
          'inspectPhrase' => phraseInspection,
          'prepareImport' => {'protection': 'tee'},
          'save' => () {
            saved = true;
            return {'protection': 'tee'};
          }(),
          'unlock' => {'changeDetection': true},
          'exportAccount' => ++exports == 1 ? await reply.future : ['UR:ZCASH-ACCOUNTS/1-1/CD'],
          _ => null,
        };
        await importSigner(tester);
        await tester.tap(find.text('Show account code'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        final route = ModalRoute.of(
          tester.element(find.textContaining('Show this code to Vizor.')),
        );
        expect(route, isA<VaultRoute<void>>());
        expect((route as VaultRoute<void>).allowSnapshotting, isFalse);
        final export = calls.lastWhere((call) => call.method == 'exportAccount');
        await authorizationEnded(export.arguments['opId'] as int, true);
        if (!lateReply) {
          reply.complete(['UR:ZCASH-ACCOUNTS/1-1/AB']);
          await tester.pumpAndSettle();
          expect(find.byType(AnimatedUrQr), findsOneWidget);
        }
        background(tester);
        resume(tester);
        if (lateReply) reply.complete(['UR:ZCASH-ACCOUNTS/1-1/AB']);
        final qr = find.byType(AnimatedUrQr, skipOffstage: false);
        await tester.pump();
        expect(qr, findsNothing, reason: 'first resumed frame');
        for (final frame in [16, 64, 128, 250]) {
          await tester.pump(Duration(milliseconds: frame));
          expect(qr, findsNothing, reason: 'outgoing route transition');
        }
        await tester.pumpAndSettle();
        expect(find.byType(AnimatedUrQr), findsNothing);
        expect(find.byType(HomeScreen), findsNothing);
        expect(find.text('Unlock'), findsOneWidget);
        expect((await const SeedVault().status()).protection, 'tee');
        await tapText(tester, 'Unlock');
        await tapText(tester, 'Connect Vizor');
        expect(tester.widget<AnimatedUrQr>(find.byType(AnimatedUrQr)).parts, [
          'UR:ZCASH-ACCOUNTS/1-1/CD',
        ]);
        expect(exports, 2);
      });
    }

    testWidgets('locking cancels setup export queued behind status before native auth', (
      tester,
    ) async {
      var saved = false;
      final pendingStatus = Completer<Object?>();
      handler = (call) async => switch (call.method) {
        'status' => saved ? await pendingStatus.future : emptyVault,
        'inspectPhrase' => phraseInspection,
        'prepareImport' => {'protection': 'tee'},
        'save' => () {
          saved = true;
          return {'protection': 'tee'};
        }(),
        'unlock' => {'changeDetection': true},
        'exportAccount' => ['UR:ZCASH-ACCOUNTS/1-1/CD'],
        _ => null,
      };
      await importSigner(tester);
      await tester.tap(find.text('Show account code'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(calls.where((call) => call.method == 'status'), hasLength(2));
      expect(find.textContaining('Show this code to Vizor.'), findsOneWidget);
      expect(SeedVault.authenticationInProgress, isFalse);
      background(tester);
      resume(tester);
      pendingStatus.complete(signer);
      await tester.pumpAndSettle();
      expect(calls.where((call) => call.method == 'exportAccount'), isEmpty);
      expect(find.byType(AnimatedUrQr), findsNothing);
      await tapText(tester, 'Unlock');
      await tapText(tester, 'Connect Vizor');
      expect(calls.where((call) => call.method == 'exportAccount'), hasLength(1));
      expect(find.byType(AnimatedUrQr), findsOneWidget);
    });

    testWidgets(
      'authorized partial erase cannot be cancelled and recovered status dismisses Home',
      (tester) async {
        await unlockedGate(tester);
        var pending = false;
        var erased = false;
        handler = (call) async {
          if (call.method == 'erase') {
            pending = true;
            throw PlatformException(code: 'ERASE_PENDING', message: 'Finish erasing.');
          }
          if (call.method == 'status') {
            erased |= pending;
            pending = false;
            if (erased) return {'hasSigner': false, 'ready': true, 'protection': 'tee'};
          }
          return signer;
        };
        await tester.tap(find.byTooltip('Settings'));
        await tester.pumpAndSettle();
        await tapText(tester, 'Erase this wallet');
        await tester.ensureVisible(find.byType(CheckboxListTile));
        await tester.tap(find.byType(CheckboxListTile));
        await tester.ensureVisible(find.byType(TextField));
        await tester.enterText(find.byType(TextField), 'ERASE');
        await tester.pump();
        await tapText(tester, 'Erase wallet');
        expect(find.text('Keep my wallet'), findsNothing);
        expect(find.text('Finish erasing'), findsOneWidget);
        Navigator.of(tester.element(find.byType(EraseSignerScreen))).pop();
        await tester.pumpAndSettle();
        Navigator.of(tester.element(find.byType(SettingsScreen))).pop();
        await tester.pumpAndSettle();
        expect(find.text('Skip intro'), findsOneWidget);
        expect(find.byType(HomeScreen), findsNothing);
        expect(find.byType(SettingsScreen), findsNothing);
        expect(calls.where((call) => call.method == 'erase'), hasLength(1));
      },
    );

    testWidgets('an erase reply after backgrounding reconciles the locked gate', (tester) async {
      await unlockedGate(tester);
      final reply = Completer<Object?>();
      var erased = false;
      handler = (call) async => switch (call.method) {
        'erase' => await reply.future,
        'status' => {'hasSigner': !erased, 'ready': true, 'protection': 'tee'},
        _ => null,
      };
      await tester.tap(find.byTooltip('Settings'));
      await tester.pumpAndSettle();
      await tapText(tester, 'Erase this wallet');
      await tester.ensureVisible(find.byType(CheckboxListTile));
      await tester.tap(find.byType(CheckboxListTile));
      await tester.ensureVisible(find.byType(TextField));
      await tester.enterText(find.byType(TextField), 'ERASE');
      await tester.pump();
      await tester.tap(find.text('Erase wallet'));
      await tester.pump();
      final opId = calls.lastWhere((call) => call.method == 'erase').arguments['opId'] as int;
      await authorizationEnded(opId, true);
      background(tester);
      resume(tester);
      erased = true;
      reply.completeError(PlatformException(code: 'ERASE_PENDING'));
      await tester.pumpAndSettle();
      expect(find.text('Skip intro'), findsOneWidget);
      expect(find.byType(HomeScreen), findsNothing);
      expect(find.byType(EraseSignerScreen), findsNothing);
    });

    testWidgets('pending erase on reopen only offers to finish the authorized cleanup', (
      tester,
    ) async {
      var pending = true;
      handler = (call) async {
        if (call.method == 'finishErase') pending = false;
        if (call.method != 'status') return null;
        return {
          'hasSigner': false,
          'ready': !pending,
          'erasePending': pending,
          'protection': 'tee',
        };
      };
      await tester.pumpWidget(const MaterialApp(home: VaultGate()));
      await tester.pumpAndSettle();
      expect(find.text('Keep my wallet'), findsNothing);
      expect(find.text('Skip intro'), findsNothing);
      await tapText(tester, 'Finish erasing');
      expect(find.text('Skip intro'), findsOneWidget);
      expect(calls.map((call) => call.method), ['status', 'finishErase', 'status']);
    });

    testWidgets('home shows no change detection chip', (tester) async {
      await unlockedGate(tester, changeDetection: true);
      expect(find.textContaining('Change detection'), findsNothing);
    });
  });
}
