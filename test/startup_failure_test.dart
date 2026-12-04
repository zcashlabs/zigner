import 'package:airgapped_zcash_signer/main.dart';
import 'package:airgapped_zcash_signer/src/security/seed_vault.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'a Rust library that cannot load shows a fixed error and touches no vault',
    (tester) async {
      final calls = <MethodCall>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SeedVault.channel,
        (call) async {
          calls.add(call);
          return null;
        },
      );
      await runZigner(() async => throw StateError('dlopen failed'));
      await tester.pumpAndSettle();
      expect(find.text(StartupFailureApp.message), findsOneWidget);
      expect(calls, isEmpty);
    },
  );
}
