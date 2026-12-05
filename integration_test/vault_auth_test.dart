import 'dart:async';

import 'package:airgapped_zcash_signer/src/app.dart';
import 'package:airgapped_zcash_signer/src/rust/api/vizor.dart';
import 'package:airgapped_zcash_signer/src/rust/frb_generated.dart';
import 'package:airgapped_zcash_signer/src/security/seed_vault.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'vault_fixtures.dart';

// Run only in the separate .vault_test debug application. The public BIP-39
// vector below must never be used in the ordinary app or for funds.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(RustLib.init);
  testWidgets('real StrongBox authentication saves, exports and signs through JNI', (
    tester,
  ) async {
    final identity = await SeedVault.channel.invokeMethod<String>(
      'selfTestApplicationId',
    );
    expect(
      identity,
      'org.zcash.airgap.airgapped_zcash_signer.vault_test',
      reason: 'Run with ORG_GRADLE_PROJECT_zignerVaultSelfTest=true to isolate the test from the user vault.',
    );
    final before = await const SeedVault().status();
    expect(
      before.hasSigner,
      false,
      reason: 'Use a fresh isolated self-test installation.',
    );
    expect(before.ready, true, reason: before.error);
    expect(before.protection, anyOf('strongbox', 'tee'));
    await tester.pumpWidget(const SignerApp());
    await tester.pumpAndSettle();
    Future<void> tap(String text) async {
      await tester.ensureVisible(find.text(text));
      await tester.tap(find.text(text));
      await tester.pumpAndSettle();
    }

    Future<void> until(bool Function() done, String phase) async {
      final deadline = DateTime.now().add(const Duration(minutes: 3));
      while (!done() && DateTime.now().isBefore(deadline)) {
        await tester.pump(const Duration(milliseconds: 200));
        // Let Android deliver its authentication result while the app is inactive.
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 100)),
        );
      }
      expect(
        done(),
        true,
        reason:
            '$phase needs Android fingerprint or device-credential authentication.',
      );
    }

    await tap('Get started');
    await tap('Continue');
    await tap('I have a recovery phrase');
    await tester.enterText(
      find.byType(TextField),
      'abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about',
    );
    await until(
      () =>
          tester
              .widget<FilledButton>(
                find.widgetWithText(FilledButton, 'Continue'),
              )
              .onPressed !=
          null,
      'Phrase validation',
    );
    await tap('Continue');
    await tap('I used an extra passphrase');
    await tester.enterText(find.byType(TextField).at(0), 'TREZOR');
    await tester.enterText(find.byType(TextField).at(1), 'TREZOR');
    await tap('Continue with passphrase');
    // Avoid pumpAndSettle here: the app waits on a real system authentication.
    await tester.tap(find.text('Unlock to protect'));
    // ignore: avoid_print
    print(
      'SELF_TEST_SAVE_PROMPT: authenticate on the Pixel to save the isolated public test vector.',
    );
    await until(
      () => find.text('Your signer\nis ready.').evaluate().isNotEmpty,
      'Saving the signer',
    );
    final saved = await const SeedVault().status();
    expect(saved.hasSigner, true);
    expect(
      saved.backupChecked,
      false,
    ); // Import is not a paper-backup verification.
    // ignore: avoid_print
    print(
      'SELF_TEST_SAVE_PASSED: ${saved.protection}. Two more prompts verify export and signing.',
    );
    Future<T> authenticated<T>(Future<T> Function() call, String phase) async {
      T? value;
      Object? error;
      var done = false;
      unawaited(
        call().then(
          (v) {
            value = v;
            done = true;
          },
          onError: (Object e) {
            error = e;
            done = true;
          },
        ),
      );
      await until(() => done, phase);
      expect(error, isNull, reason: '$phase must succeed after saving.');
      return value as T;
    }

    // ignore: avoid_print
    print('SELF_TEST_EXPORT_PROMPT: authenticate to export the viewing key.');
    final parts = await authenticated(
      () => const SeedVault().exportAccount(),
      'Exporting the viewing key',
    );
    expect(parts, goldenExportParts);
    // ignore: avoid_print
    print(
      'SELF_TEST_EXPORT_PASSED: the JNI export matches the golden UR parts.',
    );

    final cbor = Uint8List.fromList([
      for (var i = 0; i < signBatchFixtureHex.length; i += 2)
        int.parse(signBatchFixtureHex.substring(i, i + 2), radix: 16),
    ]);
    final review = inspectVizorBatch(cbor: cbor);
    expect(review.feeZat, BigInt.from(10000));
    expect(review.outputs, hasLength(2));
    expect(review.hiddenZeroValueOutputs, 0);
    // ignore: avoid_print
    print('SELF_TEST_SIGN_PROMPT: authenticate to sign the fixture batch.');
    final signed = await authenticated(
      () => const SeedVault().signBatch(cbor, review.requestDigest),
      'Signing the fixture batch',
    );
    expect(signed.requestIdHex, signBatchFixtureRequestIdHex);
    expect(signed.signatureCount, 1);
    expect(signed.urParts, isNotEmpty);
    // ignore: avoid_print
    print('SELF_TEST_SIGN_PASSED: the JNI signer signed the fixture batch.');
  });
}
