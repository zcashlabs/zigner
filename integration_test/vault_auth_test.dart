import 'package:airgapped_zcash_signer/src/app.dart';
import 'package:airgapped_zcash_signer/src/rust/api/vizor.dart';
import 'package:airgapped_zcash_signer/src/rust/frb_generated.dart';
import 'package:airgapped_zcash_signer/src/screens/review_screen.dart';
import 'package:airgapped_zcash_signer/src/screens/signature_screen.dart';
import 'package:airgapped_zcash_signer/src/security/seed_vault.dart';
import 'package:airgapped_zcash_signer/src/widgets/animated_ur_qr.dart';
import 'package:airgapped_zcash_signer/src/widgets/backup_quiz.dart';
import 'package:airgapped_zcash_signer/src/widgets/qr_camera.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:qr_flutter/qr_flutter.dart';

import 'vault_fixtures.dart';
import 'vault_test_support.dart';

const _vault = SeedVault();
const _importWords = [
  'abandon',
  'abandon',
  'abandon',
  'abandon',
  'abandon',
  'abandon',
  'abandon',
  'abandon',
  'abandon',
  'abandon',
  'abandon',
  'about',
];
const _useOpticalCamera = bool.fromEnvironment('ZIGNER_OPTICAL_CAMERA');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(RustLib.init);
  testWidgets('isolated authenticated fixture workflow across a process restart', (tester) async {
    final run = VaultDeviceRun(tester);
    await requireIsolatedApp();
    expect(await selfTest.invokeMethod<bool>('nativeReady'), isTrue);
    final phase = await selfTest.invokeMethod<String>('beginFixtureRun');
    expect(phase, anyOf('start', 'restart', 'retry'));
    final status = await _vault.status();
    expect(status.ready, isTrue, reason: status.error);
    expect(status.protection, anyOf('strongbox', 'tee'));
    await run.until(
      () => tester.binding.lifecycleState == AppLifecycleState.resumed,
      'Unlock the Pixel and leave the self-test app visible.',
    );
    await tester.pumpWidget(const SignerApp());
    await tester.pumpAndSettle();

    if (phase == 'restart' || phase == 'retry') {
      expect(status.hasSigner, isTrue);
      if (phase == 'restart') expect(status.changeDetection, isTrue);
      await _afterRestart(run);
      run.report('RESTART_REPAIR_BACKUP_ERASE_PASSED');
    } else {
      expect(status.hasSigner, isFalse);
      await _createAndErase(run);
      await _import(run);
      await _setupExportRelock(run);
      await _export(run);
      await _sign(run);
      await selfTest.invokeMethod<void>('completeFixtureStart');
      run.report('CREATE_IMPORT_EXPORT_SIGN_PASSED');
    }
  });
}

Future<void> _createAndErase(VaultDeviceRun run) async {
  await _beginSetup(run, 'Create a new wallet');
  await run.tap("I'm ready — show my words");
  await run.tap('Show my words');
  await run.tap("I've written them down");
  await _answerQuiz(run, [...List.filled(23, 'abandon'), 'art'], tryWrongWord: true);

  await run.tap('Continue');
  await run.prompt('Lock with fingerprint or PIN', 'Cancel the first save prompt.');
  await run.untilTextContaining('Authentication was cancelled');
  expect((await _vault.status()).hasSigner, isFalse);

  await _protect(run);
  await run.tap('I’ll do this later');
  expect((await _vault.status()).backupChecked, isTrue);
  await _openErase(run);
  await run.prompt('Erase wallet', 'Authenticate to erase the public creation fixture.');
  await run.untilText('Is this phone ready to be a vault?');
  await expectNoVaultArtifacts();
}

Future<void> _beginSetup(VaultDeviceRun run, String choice) async {
  if (!(await _vault.status()).introSeen) await run.tap('Skip intro');
  await run.tap('Continue');
  await run.tap(choice);
}

Future<void> _protect(VaultDeviceRun run) async {
  await run.prompt('Lock with fingerprint or PIN', 'Authenticate to save the public fixture.');
  await run.untilText('One more unlock.');
  await run.prompt('Unlock to finish', 'Authenticate to seal the viewing keys.');
  await run.untilText('Show this code to Vizor.');
}

Future<void> _import(VaultDeviceRun run) async {
  final tester = run.tester;
  await _beginSetup(run, 'I already have recovery words');
  await run.tap('12 words');
  for (final (index, word) in _importWords.indexed) {
    final field = find.byKey(ValueKey('restore-word-$index'));
    await tester.ensureVisible(field);
    await tester.enterText(field, word);
  }
  await run.until(
    () => tester.widget<FilledButton>(find.byType(FilledButton)).onPressed != null,
    'Public BIP-39 phrase validation',
  );
  await run.tap('Continue');
  await run.tap('Yes, I added one');
  await tester.enterText(find.byType(TextField).at(0), 'TREZOR');
  await tester.enterText(find.byType(TextField).at(1), 'TREZOR');
  await run.tap('Continue');
  await run.tap('Continue');
  await _protect(run);
  final saved = await _vault.status();
  expect(saved.hasSigner, isTrue);
  expect(saved.changeDetection, isTrue);
  expect(saved.backupChecked, isFalse);
}

Future<void> _setupExportRelock(VaultDeviceRun run) async {
  await run.tester.pumpAndSettle();
  await run.prompt('Show account code', 'Authenticate to export the account directly from setup.');
  await _checkAccountQr(run);
  bool? qrOnFirstFrame;
  final lifecycle = AppLifecycleListener(
    onResume: () {
      run.tester.binding.addPostFrameCallback((_) {
        qrOnFirstFrame ??= find.byType(AnimatedUrQr, skipOffstage: false).evaluate().isNotEmpty;
      });
    },
  );
  try {
    run.report('Press Home and reopen the isolated app while the setup account QR is showing.');
    await run.until(() => qrOnFirstFrame != null, 'First frame after reopening during export');
    expect(qrOnFirstFrame, isFalse);
  } finally {
    lifecycle.dispose();
  }
  await run.untilText('Unlock');
  await run.until(
    () => run.tester.binding.lifecycleState == AppLifecycleState.resumed,
    'Foreground after setup export',
  );
  expect(find.byType(AnimatedUrQr), findsNothing);
  run.report('SETUP_EXPORT_RELOCK_PASSED');
  await run.prompt('Unlock', 'Authenticate to open the signer after setup export relocked.');
  await run.untilText('Sign a payment');
}

Future<void> _export(VaultDeviceRun run) async {
  await run.tester.pumpAndSettle();
  await run.tapFinder(find.byTooltip('Settings'));
  await run.prompt('Connect Vizor', 'Authenticate to show the fixture account QR.');
  await _checkAccountQr(run);
  await run.tap('Vizor has it — done');
  await run.tapFinder(find.byTooltip('Go back'));
}

Future<void> _checkAccountQr(VaultDeviceRun run) async {
  final animation = find.byType(AnimatedUrQr);
  await run.until(() => animation.evaluate().isNotEmpty, 'Account QR');
  expect(run.tester.widget<AnimatedUrQr>(animation).parts, goldenExportParts);
  await run.tester.pump(const Duration(milliseconds: 450));
  expect(find.byType(QrImageView), findsOneWidget);
}

Future<void> _sign(VaultDeviceRun run) async {
  await _scanRequest(run, parts: mixedBatchFixtureParts);
  final review = run.tester.widget<ReviewScreen>(find.byType(ReviewScreen)).review;
  expect(review.labelled, isTrue);
  expect(review.requestIdHex, mixedBatchFixtureId);
  expect(review.sentTotalZat, BigInt.from(250000));
  expect(review.changeTotalZat, BigInt.from(740000));
  expect(review.feeZat, BigInt.from(20000));
  expect(review.ownAddressTotalZat, BigInt.from(990000));
  expect(review.orchardSpendCount, 1);
  expect(review.ironwoodSpendCount, 1);
  expect(review.outputs.map((output) => output.kind), [
    OutputKind.sentToOthers,
    OutputKind.change,
    OutputKind.ownAddress,
  ]);

  await run.tap(confirmationLabel(review));
  await run.prompt('Approve and sign', 'Cancel the first signing prompt.');
  final locked = find.text('Unlock');
  await run.until(
    () =>
        find.textContaining('Authentication was cancelled').evaluate().isNotEmpty ||
        locked.evaluate().isNotEmpty,
    'Cancelled signing',
  );
  expect(find.byType(SignatureScreen), findsNothing);
  if (locked.evaluate().isNotEmpty) {
    await run.prompt('Unlock', 'Authenticate to retry after backgrounding.');
    await run.untilText('Sign a payment');
    await _scanRequest(run, parts: mixedBatchFixtureParts);
    await run.tap(confirmationLabel(review));
  }
  await run.prompt('Approve and sign', 'Authenticate to sign the public PCZT fixture.');
  await run.until(() => find.byType(SignatureScreen).evaluate().isNotEmpty, 'Signature QR');
  final signature = run.tester.widget<SignatureScreen>(find.byType(SignatureScreen)).signature;
  expect(signature.requestIdHex, mixedBatchFixtureId);
  expect(signature.signatureCount, 2);
  expect(signature.urParts, isNotEmpty);
  expect(signature.urParts.every((part) => part.startsWith('UR:ZCASH-BATCH-SIG-RESULT/')), isTrue);
  expect(find.byType(QrImageView), findsOneWidget);
  IntegrationTestWidgetsFlutterBinding.instance.reportData = {
    'requestIdHex': signature.requestIdHex,
    'urParts': signature.urParts,
  };
  await run.tap('Vizor has it — done');
}

Future<void> _scanRequest(VaultDeviceRun run, {required List<String> parts}) async {
  final tester = run.tester;
  if (!_useOpticalCamera) {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      QrCamera.permissionChannel,
      (_) async => 'denied',
    );
  }
  await run.tap('Sign a payment');
  if (_useOpticalCamera) {
    run.report('Allow the isolated app camera and scan the ${parts.length}-frame fixture.');
  } else {
    expect(find.text('Allow camera'), findsOneWidget);
    void frame(String text) => tester.widget<QrCamera>(find.byType(QrCamera)).onCode(text);
    frame('UR:ZCASH-SIGN-BATCH/1-2/invalid');
    frame("UR:ZCASH-SIGN-BATCH/1-2/${'A' * 4297}");
    frame(parts.first);
    frame(parts.first);
    await tester.pumpAndSettle();
    await run.tap('Reset scan');
    for (final part in parts.reversed) {
      frame(part);
    }
  }
  await run.until(() => find.byType(ReviewScreen).evaluate().isNotEmpty, 'Fixture review');
}

Future<void> _afterRestart(VaultDeviceRun run) async {
  expect(find.text('Unlock'), findsOneWidget);
  expect((await _vault.status()).backupChecked, isFalse);
  expect(await selfTest.invokeMethod<bool>('dropViewFile'), isTrue);

  await run.prompt('Unlock', 'Authenticate after restarting with a lost view file.');
  await run.until(() => SeedVault.authenticationInProgress, 'Outstanding unlock');
  await expectLater(
    SeedVault.channel.invokeMethod<void>('status'),
    throwsA(isA<PlatformException>().having((e) => e.code, 'code', 'BUSY')),
  );
  await run.untilText('Sign a payment');
  await _scanRequest(run, parts: signBatchFixtureParts);
  expect(run.tester.widget<ReviewScreen>(find.byType(ReviewScreen)).review.labelled, isFalse);
  await run.tap('Turn it on');
  await run.prompt('Unlock to start', 'Authenticate to derive the replacement viewing keys.');
  await run.until(
    () => SeedVault.authenticationCompleted.value.succeeded,
    'View-key authorization',
  );
  run.report('Authenticate a second time to seal the replacement view key.');
  await run.untilText('Change detection\nis on.');
  await run.tap('Done');
  await _export(run);

  run.report('Press Home, then reopen the isolated app to verify relocking.');
  await run.untilText('Unlock');
  await run.until(
    () => run.tester.binding.lifecycleState == AppLifecycleState.resumed,
    'Foreground after relock',
  );
  await run.prompt('Unlock', 'Authenticate to reopen the repaired signer.');
  await run.untilText('Sign a payment');

  await run.tapFinder(find.byTooltip('Settings'));
  await run.tap('Practice backup check');
  await run.prompt('Unlock', 'Authenticate to practice the public paper backup.');
  await run.until(() => find.byType(BackupQuiz).evaluate().isNotEmpty, 'Backup practice');
  await _answerQuiz(run, _importWords);
  await run.tap('Done');
  expect((await _vault.status()).backupChecked, isTrue);

  await run.tap('Erase this wallet');
  await run.tap('Keep my wallet');
  expect((await _vault.status()).hasSigner, isTrue);
  await _openErase(run, fromSettings: true);
  await run.prompt('Erase wallet', 'Authenticate to erase the imported fixture.');
  await run.untilText('Is this phone ready to be a vault?');
  await expectNoVaultArtifacts();
  expect((await _vault.status()).hasSigner, isFalse);
}

Future<void> _openErase(VaultDeviceRun run, {bool fromSettings = false}) async {
  if (!fromSettings) await run.tapFinder(find.byTooltip('Settings'));
  await run.tap('Erase this wallet');
  await run.tapFinder(find.byType(CheckboxListTile));
  await run.tester.enterText(find.byType(TextField), 'ERASE');
  await run.tester.pump();
}

Future<void> _answerQuiz(
  VaultDeviceRun run,
  List<String> words, {
  bool tryWrongWord = false,
}) async {
  final quiz = find.byType(BackupQuiz);
  for (var index = 0; index < 3; index++) {
    final question = run.tester.widget<BackupQuiz>(quiz).questions[index];
    final answer = words[question.index];
    Finder button(String word) =>
        find.descendant(of: quiz, matching: find.widgetWithText(OutlinedButton, word));
    if (index == 0 && tryWrongWord) {
      await run.tapFinder(button(question.choices.firstWhere((word) => word != answer)));
      expect(find.textContaining("That's not word #"), findsOneWidget);
      expect((await _vault.status()).hasSigner, isFalse);
    }
    await run.tapFinder(button(answer));
  }
  await run.untilText('Your backup is good.');
}
