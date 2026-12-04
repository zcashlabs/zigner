import 'package:airgapped_zcash_signer/src/security/seed_vault.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const vault = SeedVault();

  test('Android read-only message bytes become an owned seed that callers can wipe', () async {
    const codec = StandardMethodCodec();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final expected = List<int>.generate(64, (i) => i);
    ByteData readOnlyEnvelope(Object value) {
      final envelope = codec.encodeSuccessEnvelope(value);
      return ByteData.sublistView(
        Uint8List.sublistView(envelope).asUnmodifiableView(),
      );
    }

    messenger.setMockMessageHandler(SeedVault.channel.name, (message) async {
      final method = codec.decodeMethodCall(message).method;
      return readOnlyEnvelope(
        method == 'readSeed'
            ? Uint8List.fromList(expected)
            : {'hasSigner': true},
      );
    });
    final platformView = codec.decodeEnvelope(
      readOnlyEnvelope(Uint8List.fromList(expected)),
    ) as Uint8List;
    expect(
      () => platformView.fillRange(0, platformView.length, 0),
      throwsUnsupportedError,
    );
    final seed = await vault.readSeed();
    expect(seed, orderedEquals(expected));
    seed.fillRange(0, seed.length, 0);
    expect(seed, everyElement(0));
    expect(platformView, orderedEquals(expected));
  });
}
