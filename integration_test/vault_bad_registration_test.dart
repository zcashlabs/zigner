import 'package:airgapped_zcash_signer/src/security/seed_vault.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'vault_test_support.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('bad JNI registration refuses seed work before a prompt', (tester) async {
    await requireIsolatedApp();
    expect(await selfTest.invokeMethod<bool>('nativeReady'), isFalse);
    await expectNoVaultArtifacts();
    await expectLater(
      const SeedVault().exportAccount(),
      throwsA(
        isA<PlatformException>().having(
          (error) => error.message,
          'message',
          contains('signing component'),
        ),
      ),
    );
    expect(SeedVault.authenticationCompleted.value.succeeded, isFalse);
    await expectNoVaultArtifacts();
  });
}
