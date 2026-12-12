import 'package:airgapped_zcash_signer/src/security/seed_vault.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const isolatedAppId = 'org.zcash.airgap.airgapped_zcash_signer.vault_test';
const selfTest = MethodChannel('org.zcash.zigner/self_test');

Future<void> requireIsolatedApp() async {
  expect(
    await SeedVault.channel.invokeMethod<String>('selfTestApplicationId'),
    isolatedAppId,
    reason: 'Run only with the verified isolated self-test APK.',
  );
}

Future<void> expectNoVaultArtifacts() async {
  expect(await selfTest.invokeMapMethod<String, bool>('storage'), {
    'vaultKey': false,
    'viewKey': false,
    'vaultFile': false,
    'viewFile': false,
    'eraseMarker': false,
  });
}

class VaultDeviceRun {
  const VaultDeviceRun(this.tester);

  final WidgetTester tester;

  void report(String message) {
    // ignore: avoid_print
    print('ZIGNER_DEVICE_TEST $message');
  }

  Future<void> tap(String text) => tapFinder(find.text(text));

  Future<void> tapFinder(Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  Future<void> prompt(String button, String instruction) async {
    final finder = find.text(button);
    await tester.ensureVisible(finder);
    report(instruction);
    await tester.tap(finder);
    await tester.pump();
  }

  Future<void> untilText(String text) => until(() => find.text(text).evaluate().isNotEmpty, text);

  Future<void> untilTextContaining(String text) =>
      until(() => find.textContaining(text).evaluate().isNotEmpty, text);

  Future<void> until(bool Function() done, String phase) async {
    const polls = 900;
    for (var poll = 0; poll < polls && !done(); poll++) {
      await tester.pump(const Duration(milliseconds: 100));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
    }
    expect(done(), isTrue, reason: phase);
    await tester.pump();
  }
}
