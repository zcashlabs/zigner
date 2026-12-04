import 'dart:async';

import 'package:airgapped_zcash_signer/src/screens/home_screen.dart';
import 'package:airgapped_zcash_signer/src/security/seed_vault.dart';
import 'package:airgapped_zcash_signer/src/security/vault_gate.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const codec = StandardMethodCodec();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<MethodCall> calls;
  late Future<Object?> Function(MethodCall call) handler;

  /// Delivers Kotlin's `authorizationEnded` signal to Dart.
  Future<void> authorizationEnded(int opId, bool authorized) =>
      messenger.handlePlatformMessage(
        SeedVault.channel.name,
        codec.encodeMethodCall(
          MethodCall('authorizationEnded', {
            'opId': opId,
            'authorized': authorized,
          }),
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

  test(
    'export and signing return only QR text and signatures, never raw bytes',
    () async {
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
      final signed = await const SeedVault().signBatch(cbor, 'f' * 64);
      expect(signed.requestIdHex, 'ab');
      expect(signed.signatureCount, 2);
      expect(signed.urParts, ['UR:ZCASH-BATCH-SIG-RESULT/1-1/CD']);
      final sign = calls.last;
      expect(sign.method, 'signBatch');
      expect(sign.arguments['cbor'], cbor);
      expect(sign.arguments['requestDigest'], 'f' * 64);
      expect(sign.arguments['opId'], isA<int>());
      expect(calls.map((c) => c.method), isNot(contains('readSeed')));
    },
  );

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

  test(
    'VAULT_INTERRUPTED becomes VaultInterrupted and signals the session',
    () async {
      handler = (call) async => throw PlatformException(
        code: 'VAULT_INTERRUPTED',
        message: 'Zigner was locked because you left it.',
      );
      final before = SeedVault.sessionInterrupted.value;
      await expectLater(
        const SeedVault().exportAccount(),
        throwsA(isA<VaultInterrupted>()),
      );
      expect(SeedVault.sessionInterrupted.value, before + 1);
      expect(SeedVault.authenticationInProgress, false);
    },
  );

  group('vault gate', () {
    Future<void> unlockedGate(WidgetTester tester) async {
      handler = (call) async => switch (call.method) {
        'status' => {'hasSigner': true, 'ready': true, 'protection': 'tee'},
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
      handler = (call) => call.method == 'exportAccount'
          ? Completer<Object?>().future
          : Future.value(null);
      const SeedVault().exportAccount().ignore();
      await tester.pump();
      return calls
              .lastWhere((c) => c.method == 'exportAccount')
              .arguments['opId']
          as int;
    }

    testWidgets('authorizationEnded(true), a lost reply, then pause locks', (
      tester,
    ) async {
      await unlockedGate(tester);
      final opId = await pendingExport(tester);
      await authorizationEnded(opId, true);
      background(tester);
      resume(tester); // Frames are drawn again only after resuming.
      await tester.pumpAndSettle();
      expect(find.text('Unlock to open signer'), findsOneWidget);
    });

    testWidgets(
      'pause during the prompt, then authorizationEnded(true), keeps the session',
      (tester) async {
        await unlockedGate(tester);
        final opId = await pendingExport(tester);
        background(tester);
        await tester.pump();
        resume(tester);
        await authorizationEnded(opId, true);
        await tester.pumpAndSettle();
        expect(find.byType(HomeScreen), findsOneWidget);
      },
    );

    testWidgets(
      'pause during the prompt, then authorizationEnded(false), locks',
      (tester) async {
        await unlockedGate(tester);
        final opId = await pendingExport(tester);
        background(tester);
        await tester.pump();
        resume(tester);
        await authorizationEnded(opId, false);
        await tester.pumpAndSettle();
        expect(find.text('Unlock to open signer'), findsOneWidget);
      },
    );

    testWidgets('VAULT_INTERRUPTED locks even without a pause', (tester) async {
      await unlockedGate(tester);
      handler = (call) async => call.method == 'exportAccount'
          ? throw PlatformException(code: 'VAULT_INTERRUPTED', message: 'x')
          : null;
      await expectLater(
        const SeedVault().exportAccount(),
        throwsA(isA<VaultInterrupted>()),
      );
      await tester.pumpAndSettle();
      expect(find.text('Unlock to open signer'), findsOneWidget);
    });
  });
}
