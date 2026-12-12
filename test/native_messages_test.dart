import 'dart:io';

import 'package:airgapped_zcash_signer/src/security/seed_vault.dart';
import 'package:flutter_test/flutter_test.dart';

/// Dart recognises these Android replies by their exact text, so a change on
/// one side alone must fail here.
void main() {
  const kotlin = 'android/app/src/main/kotlin/org/zcash/airgap/airgapped_zcash_signer';
  test('E_REVIEW message matches Android', () {
    final source = File('$kotlin/NativeErrors.kt').readAsStringSync();
    expect(
      source,
      matches(RegExp('REVIEW_MESSAGE\\s*=\\s*"${RegExp.escape(reviewLabelsRefused)}"')),
    );
  });
  test('seal expiry message matches Android', () {
    final source = File('$kotlin/SeedVaultChannel.kt').readAsStringSync();
    expect(source, matches(RegExp('SEAL_EXPIRED\\s*=\\s*"${RegExp.escape(sealExpired)}"')));
  });
}
