import 'package:airgapped_zcash_signer/src/app.dart';
import 'package:airgapped_zcash_signer/src/security/seed_vault.dart';
import 'package:airgapped_zcash_signer/src/rust/frb_generated.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:flutter/widgets.dart';

import 'vault_test_support.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(RustLib.init);

  testWidgets('verifies real hardware protection and renders without unlocking a seed', (
    tester,
  ) async {
    await requireIsolatedApp();
    expect(await selfTest.invokeMethod<bool>('nativeReady'), isTrue);
    final status = await const SeedVault().status();
    expect(status.hasSigner, isFalse);
    expect(status.ready, isTrue, reason: status.error);
    expect(status.protection, anyOf('strongbox', 'tee'));
    await expectNoVaultArtifacts();
    final run = VaultDeviceRun(tester);
    await run.until(
      () => tester.binding.lifecycleState == AppLifecycleState.resumed,
      'Unlock the phone and leave the isolated app in the foreground.',
    );
    await tester.pumpWidget(const SignerApp());
    await tester.pumpAndSettle();
    if (!status.introSeen) await run.tap('Skip intro');
    expect(find.text(status.protectionLabel), findsOneWidget);
    expect(status.internetPermission, isTrue);
    expect(find.text('Screen lock is on'), findsOneWidget);
    await run.tap('Continue');
    expect(find.text('Create a new wallet'), findsOneWidget);
    expect(find.text('I already have recovery words'), findsOneWidget);
    run.report('HARDWARE_AND_STARTUP_PASSED (${status.protection})');
  });
}
