import 'dart:async';

import 'package:airgapped_zcash_signer/src/screens/provision_screen.dart';
import 'package:airgapped_zcash_signer/src/screens/settings_screen.dart';
import 'package:airgapped_zcash_signer/src/security/seed_vault.dart';
import 'package:airgapped_zcash_signer/src/security/vault_gate.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const ready = VaultStatus(
    hasSigner: false,
    ready: true,
    protection: 'strongbox',
  );
  const publicPhrase =
      'abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about';
  final questions = [
    for (final i in [0, 11, 23])
      {
        'index': i,
        'choices': ['word${i + 1}', 'wrong', 'other', 'paper', 'check', 'test'],
      },
  ];
  late List<MethodCall> calls;
  late bool completed, cancelAuthentication, rejectImport, detectionPending;
  late int verified;
  Completer<void>? importGate;
  Completer<void>? authGate;
  setUp(() {
    calls = [];
    completed = false;
    cancelAuthentication = false;
    rejectImport = false;
    detectionPending = false;
    verified = 0;
    importGate = null;
    authGate = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SeedVault.channel, (call) async {
          calls.add(call);
          switch (call.method) {
            case 'status':
              return {
                'hasSigner': true,
                'ready': true,
                'protection': 'strongbox',
              };
            case 'generate':
              return {
                'words': List.generate(24, (i) => 'word${i + 1}'),
                'challenge': [0, 11, 23],
                'questions': questions,
              };
            case 'inspectPhrase':
              final phrase = call.arguments['mnemonic'] as String;
              return {
                'count': phrase.trim().split(RegExp(r'\s+')).length,
                'valid': phrase == publicPhrase,
                'suggestions': <String>[],
              };
            case 'checkBackupWord':
              expect(call.arguments['question'], verified);
              final correct =
                  call.arguments['word'] ==
                  ['word1', 'word12', 'word24'][verified];
              if (correct) verified++;
              return {'correct': correct, 'complete': verified == 3};
            case 'restartBackupCheck':
              verified = 0;
              return null;
            case 'prepareImport':
              await importGate?.future;
              if (rejectImport) {
                throw PlatformException(
                  code: 'VAULT_ERROR',
                  message: 'Recovery phrase checksum is invalid.',
                );
              }
              return null;
            case 'save':
            case 'unlock':
            case 'erase':
            case 'sealViewKeys':
              await authGate?.future;
              if (cancelAuthentication) {
                throw PlatformException(
                  code: 'AUTH_CANCELLED',
                  message: 'Authentication cancelled.',
                );
              }
              return call.method == 'save' && detectionPending
                  ? {'changeDetection': 'pending'}
                  : null;
            default:
              return null;
          }
        });
  });
  tearDown(
    () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SeedVault.channel, null),
  );
  Future<void> show(WidgetTester tester, {VaultStatus status = ready}) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(),
        home: ProvisionScreen(
          status: status,
          onProvisioned: () => completed = true,
          onRetry: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, String text) async {
    final finder = find.text(text);
    await tester.ensureVisible(finder);
    await tester.pumpAndSettle();
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  Future<void> choose(WidgetTester tester) async {
    await tap(tester, 'Skip intro');
    await tap(tester, 'Continue');
  }

  Future<void> create(WidgetTester tester) async {
    await choose(tester);
    await tap(tester, 'Create a new wallet');
    await tap(tester, "I'm ready — show my words");
  }

  Future<void> enterPublicPhrase(WidgetTester tester) async {
    await tap(tester, '12 words');
    for (final (index, word) in publicPhrase.split(' ').indexed) {
      final field = find.byKey(ValueKey('restore-word-$index'));
      await tester.ensureVisible(field);
      await tester.enterText(field, word);
    }
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
  }

  Future<void> enterImport(WidgetTester tester) async {
    await choose(tester);
    await tap(tester, 'I already have recovery words');
    await enterPublicPhrase(tester);
    await tap(tester, 'Continue');
  }

  void background(WidgetTester tester) {
    for (final state in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
  }

  void vaultTest(String name, WidgetTesterCallback test) {
    testWidgets(name, (tester) async {
      try {
        await test(tester);
      } finally {
        if (importGate != null && !importGate!.isCompleted) {
          importGate!.complete();
        }
        // Drain route-disposal cleanup within this test's platform-channel zone.
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      }
    });
  }

  vaultTest(
    'create hides words and requires paper, three native answers, then authentication',
    (tester) async {
      await show(tester);
      await create(tester);
      expect(find.text('word1'), findsNothing);
      expect(
        tester
            .widget<FilledButton>(
              find.widgetWithText(FilledButton, "I've written them all down"),
            )
            .onPressed,
        isNull,
      );
      await tap(tester, 'Show my words');
      expect(find.text('word1'), findsOneWidget);
      await tap(tester, "I've written them down");
      await tap(tester, 'wrong');
      expect(verified, 0);
      expect(calls.any((c) => c.method == 'save'), false);
      for (final word in ['word1', 'word12', 'word24']) {
        await tap(tester, word);
      }
      expect(calls.any((c) => c.method == 'save'), false);
      await tap(tester, 'Continue');
      await tap(tester, 'Lock with fingerprint or PIN');
      expect(calls.where((c) => c.method == 'save'), hasLength(1));
      expect(completed, false); // Ready screen precedes home.
      await tap(tester, 'I’ll do this later');
      expect(completed, true);
    },
  );
  vaultTest(
    'debug skip bypasses the quiz but still requires Android protection',
    (tester) async {
      await show(tester);
      await create(tester);
      await tap(tester, 'Show my words');
      await tap(tester, "I've written them down");
      await tap(tester, 'Skip backup check · debug only');
      expect(
        calls.where((c) => c.method == 'skipBackupCheckForDebug'),
        hasLength(1),
      );
      expect(calls.any((c) => c.method == 'checkBackupWord'), false);
      expect(calls.any((c) => c.method == 'save'), false);
      expect(find.text('Your backup is good.'), findsNothing);
      await tap(tester, 'Lock with fingerprint or PIN');
      expect(calls.where((c) => c.method == 'save'), hasLength(1));
      expect(find.text('Show this code to Vizor.'), findsOneWidget);
    },
  );

  vaultTest('setup remains scrollable with large text on a smaller screen', (
    tester,
  ) async {
    tester.platformDispatcher.textScaleFactorTestValue = 1.7;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await show(tester);
    tester.view.physicalSize = const Size(390, 700);
    await tester.pumpAndSettle();
    await create(tester);
    expect(find.text('Show my words'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  vaultTest(
    'import checks checksum, disables keyboard learning, confirms optional passphrase',
    (tester) async {
      await show(tester);
      await choose(tester);
      await tap(tester, 'I already have recovery words');
      final field = tester.widget<TextField>(find.byType(TextField).first);
      expect(field.enableIMEPersonalizedLearning, false);
      expect(field.autocorrect, false);
      expect(field.enableInteractiveSelection, false);
      await tester.enterText(find.byType(TextField).first, 'invalid');
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<FilledButton>(
              find.widgetWithText(FilledButton, 'Continue after all 24 words'),
            )
            .onPressed,
        isNull,
      );
      await enterPublicPhrase(tester);
      await tap(tester, 'Continue');
      await tap(tester, 'Yes, I added one');
      await tester.enterText(find.byType(TextField).at(0), 'public-pass');
      await tester.enterText(find.byType(TextField).at(1), 'mismatch');
      await tap(tester, 'Continue');
      expect(calls.any((c) => c.method == 'prepareImport'), false);
      await tester.enterText(find.byType(TextField).at(1), 'public-pass');
      await tap(tester, 'Continue');
      expect(
        calls
            .lastWhere((c) => c.method == 'prepareImport')
            .arguments['passphrase'],
        'public-pass',
      );
      expect(field.controller!.text, isEmpty);
      expect(find.byType(TextField), findsNothing);
      expect(find.text('Your recovery words are valid.'), findsOneWidget);
      await tap(tester, 'Continue');
      await tap(tester, 'Lock with fingerprint or PIN');
      expect(find.text('Show this code to Vizor.'), findsOneWidget);
    },
  );
  vaultTest('unavailable hardware blocks setup', (tester) async {
    await show(
      tester,
      status: const VaultStatus(
        hasSigner: false,
        ready: false,
        protection: 'unavailable',
        error: 'Set a device PIN first.',
      ),
    );
    expect(find.text('Create a new wallet'), findsNothing);
    expect(find.text('Set a device PIN first.'), findsOneWidget);
  });
  vaultTest('background abandons recovery words and unsaved draft', (
    tester,
  ) async {
    await show(tester);
    await create(tester);
    await tap(tester, 'Show my words');
    background(tester);
    await tester.pumpAndSettle();
    expect(find.text('word1'), findsNothing);
    expect(calls.any((c) => c.method == 'discardDraft'), true);
    expect(calls.any((c) => c.method == 'save'), false);
  });
  vaultTest('authentication cancellation leaves protect screen retryable', (
    tester,
  ) async {
    await show(tester);
    await enterImport(tester);
    await tap(tester, 'Continue');
    await tap(tester, 'Continue');
    cancelAuthentication = true;
    await tap(tester, 'Lock with fingerprint or PIN');
    expect(find.text('Authentication cancelled.'), findsOneWidget);
    expect(completed, false);
    cancelAuthentication = false;
    await tap(tester, 'Lock with fingerprint or PIN');
    await tap(tester, 'I’ll do this later');
    expect(completed, true);
  });
  Future<void> reachDetectStep(WidgetTester tester) async {
    detectionPending = true;
    await show(tester);
    await enterImport(tester);
    await tap(tester, 'Continue');
    await tap(tester, 'Continue');
    await tap(tester, 'Lock with fingerprint or PIN');
    expect(find.text('One more unlock.'), findsOneWidget);
  }

  vaultTest('without a pending key, saving goes straight to ready', (
    tester,
  ) async {
    await show(tester);
    await enterImport(tester);
    await tap(tester, 'Continue');
    await tap(tester, 'Continue');
    await tap(tester, 'Lock with fingerprint or PIN');
    expect(find.text('Show this code to Vizor.'), findsOneWidget);
    expect(calls.any((c) => c.method == 'sealViewKeys'), false);
  });
  vaultTest('change detection is required: the seal step has no skip', (
    tester,
  ) async {
    await reachDetectStep(tester);
    expect(find.text('Skip for now'), findsNothing);
    expect(find.textContaining('Change detection o'), findsNothing);
    await tap(tester, 'Unlock to finish');
    expect(calls.where((c) => c.method == 'sealViewKeys'), hasLength(1));
    expect(find.text('Show this code to Vizor.'), findsOneWidget);
  });
  vaultTest('cancelling the seal step asks to unlock again', (tester) async {
    await reachDetectStep(tester);
    cancelAuthentication = true;
    await tap(tester, 'Unlock to finish');
    expect(find.text(detectionNotOnYet), findsOneWidget);
    expect(find.text('Unlock to finish'), findsOneWidget);
    expect(find.text('Show this code to Vizor.'), findsNothing);
    cancelAuthentication = false;
    await tap(tester, 'Unlock to finish');
    expect(calls.where((c) => c.method == 'sealViewKeys'), hasLength(2));
    expect(find.text('Show this code to Vizor.'), findsOneWidget);
  });
  vaultTest('leaving at the seal step keeps the saved signer', (tester) async {
    await reachDetectStep(tester);
    background(tester);
    await tester.pumpAndSettle();
    expect(find.text('Show this code to Vizor.'), findsOneWidget);
  });
  vaultTest('background during failed validation clears input before reuse', (
    tester,
  ) async {
    await show(tester);
    await enterImport(tester);
    importGate = Completer<void>();
    rejectImport = true;
    await tester.tap(find.text('Continue'));
    await tester.pump();
    background(tester);
    importGate!.complete();
    await tester.pumpAndSettle();
    expect(find.text('Create a new wallet'), findsOneWidget);
    expect(completed, false);
    await tap(tester, 'I already have recovery words');
    expect(
      tester.widget<TextField>(find.byType(TextField).first).controller!.text,
      isEmpty,
    );
  });
  vaultTest(
    'privacy shield removes content from rendering and accessibility while inactive',
    (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: PrivacyShield(child: Text('sensitive test words')),
        ),
      );
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      expect(find.text('sensitive test words'), findsNothing);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(find.text('sensitive test words'), findsOneWidget);
    },
  );
  vaultTest(
    'erase needs paper acknowledgement, exact word, and native authentication',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(home: EraseSignerScreen(onErased: () => completed = true)),
      );
      final button = find.widgetWithText(FilledButton, 'Erase wallet');
      expect(tester.widget<FilledButton>(button).onPressed, isNull);
      await tester.enterText(find.byType(TextField), 'erase');
      expect(tester.widget<FilledButton>(button).onPressed, isNull);
      await tap(
        tester,
        'I have my recovery words and any extra passphrase written down.',
      );
      expect(tester.widget<FilledButton>(button).onPressed, isNull);
      await tester.enterText(find.byType(TextField), 'ERASE');
      cancelAuthentication = true;
      await tap(tester, 'Erase wallet');
      expect(completed, false);
      cancelAuthentication = false;
      await tap(tester, 'Erase wallet');
      expect(completed, true);
      expect(
        calls.lastWhere((c) => c.method == 'erase').arguments['confirmation'],
        'erase',
      );
    },
  );
  vaultTest('app opens locked and relocks on background without reading seed', (
    tester,
  ) async {
    await tester.pumpWidget(const MaterialApp(home: VaultGate()));
    await tester.pumpAndSettle();
    expect(find.text('Unlock'), findsOneWidget);
    await tap(tester, 'Unlock');
    expect(find.text('Main account'), findsOneWidget);
    expect(calls.any((c) => c.method == 'readSeed'), false);
    background(tester);
    await tester.pumpAndSettle();
    expect(find.text('Unlock'), findsOneWidget);
  });
  vaultTest(
    'cancelled system authentication after background also locks the app session',
    (tester) async {
      await tester.pumpWidget(const MaterialApp(home: VaultGate()));
      await tester.pumpAndSettle();
      await tap(tester, 'Unlock');
      authGate = Completer<void>();
      cancelAuthentication = true;
      final cancelled = const SeedVault().unlock().catchError(
        (Object _) => false,
      );
      await tester.pump();
      background(tester);
      await tester.pump();
      authGate!.complete();
      await cancelled;
      await tester.pumpAndSettle();
      expect(find.text('Unlock'), findsOneWidget);
    },
  );
}
