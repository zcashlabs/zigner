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
      () => find.text('One more unlock.').evaluate().isNotEmpty,
      'Saving the signer',
    );
    // ignore: avoid_print
    print(
      'SELF_TEST_SEAL_PROMPT: authenticate again to seal the change-detection keys.',
    );
    await tester.tap(find.text('Unlock to finish'));
    await until(
      () => find.text('Your signer\nis ready.').evaluate().isNotEmpty,
      'Sealing the change-detection keys',
    );
    expect(find.text('Change detection on'), findsOneWidget);
    final saved = await const SeedVault().status();
    expect(saved.hasSigner, true);
    expect(saved.changeDetection, true);
    expect(
      saved.backupChecked,
      false,
    ); // Import is not a paper-backup verification.
    // ignore: avoid_print
    print(
      'SELF_TEST_SAVE_PASSED: ${saved.protection}. Three more prompts verify export, signing and unlock.',
    );
    final cbor = Uint8List.fromList([
      for (var i = 0; i < signBatchFixtureHex.length; i += 2)
        int.parse(signBatchFixtureHex.substring(i, i + 2), radix: 16),
    ]);
    // The keys loaded over JNI at the end of setup label this FRB review,
    // before any unlock.
    void expectLabelled(BatchReview review) {
      expect(review.labelled, true);
      expect(review.sentTotalZat, BigInt.from(250000));
      expect(review.changeTotalZat, BigInt.from(740000));
      expect(review.ownAddressTotalZat, BigInt.zero);
      expect(review.feeZat, BigInt.from(10000));
      expect(review.outputs.map((o) => o.kind), [
        OutputKind.sentToOthers,
        OutputKind.change,
      ]);
    }

    final review = inspectVizorBatch(cbor: cbor);
    // ignore: avoid_print
    print(
      'SELF_TEST_REVIEW: labelled=${review.labelled} sent=${review.sentTotalZat} change=${review.changeTotalZat} fee=${review.feeZat}',
    );
    expectLabelled(review);
    expect(review.outputs, hasLength(2));
    expect(review.hiddenZeroValueOutputs, 0);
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

    // ignore: avoid_print
    print('SELF_TEST_SIGN_PROMPT: authenticate to sign the fixture batch.');
    final signed = await authenticated(
      () => const SeedVault().signBatch(
        cbor,
        review.requestDigest,
        review.reviewDigest,
      ),
      'Signing the fixture batch',
    );
    expect(signed.requestIdHex, signBatchFixtureRequestIdHex);
    expect(signed.signatureCount, 1);
    expect(signed.urParts, isNotEmpty);
    // ignore: avoid_print
    print(
      'SELF_TEST_SIGN_PASSED: the JNI signer confirmed the labels and signed the fixture batch.',
    );

    // Locking wipes the keys: the same request is now unlabelled.
    clearReviewSession();
    final locked = inspectVizorBatch(cbor: cbor);
    expect(locked.labelled, false);
    expect(locked.outputs.map((o) => o.kind).toSet(), {OutputKind.unlabelled});
    expect(locked.reviewDigest, isNot(review.reviewDigest));
    // ignore: avoid_print
    print(
      'SELF_TEST_UNLOCK_PROMPT: authenticate to unlock with the view-only key.',
    );
    final on = await authenticated(
      () => const SeedVault().unlock(),
      'Unlocking with the view-only key',
    );
    expect(on, true);
    final relabelled = inspectVizorBatch(cbor: cbor);
    expectLabelled(relabelled);
    expect(relabelled.reviewDigest, review.reviewDigest);
    // ignore: avoid_print
    print(
      'SELF_TEST_UNLOCK_PASSED: unlock loaded the view-only keys without the seed.',
    );
  });
}
