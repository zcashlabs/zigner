import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../integration_test/vault_fixtures.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('public request fixtures fit in camera-ready QR frames', () async {
    final groups = <String, List<String>>{
      'Orchard and Ironwood batch': mixedBatchFixtureParts,
      'Ironwood payment': signBatchFixtureParts,
    };
    final images = <String, List<String>>{};
    for (final MapEntry(:key, :value) in groups.entries) {
      final frames = <String>[];
      for (final part in value) {
        final validation = QrValidator.validate(
          data: part,
          errorCorrectionLevel: QrErrorCorrectLevel.L,
        );
        expect(validation.isValid, isTrue);
        if (const bool.fromEnvironment('ZIGNER_WRITE_OPTICAL_FIXTURE')) {
          final qr = QrPainter.withQr(qr: validation.qrCode!);
          final png = await qr.toImageData(500, format: ui.ImageByteFormat.png);
          frames.add('data:image/png;base64,${base64Encode(png!.buffer.asUint8List())}');
        }
      }
      images[key] = frames;
    }
    if (const bool.fromEnvironment('ZIGNER_WRITE_OPTICAL_FIXTURE')) {
      await _writeViewer(images);
    }
  });
}

Future<void> _writeViewer(Map<String, List<String>> images) async {
  final file = File('build/device-test/fixture-qr.html');
  await file.parent.create(recursive: true);
  await file.writeAsString('''
<!doctype html>
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Zigner public test fixture</title>
<style>
body { background: #eee; font: 18px system-ui; text-align: center; }
img { display: block; margin: 24px auto; max-width: min(72vw, 500px);
      padding: 24px; background: white; }
select { font: inherit; }
</style>
<h1>Zigner public test fixture</h1>
<label>Request <select></select></label>
<img alt="Animated public fixture request QR">
<p></p>
<script>
const frames = ${jsonEncode(images)};
const select = document.querySelector('select');
const image = document.querySelector('img');
const counter = document.querySelector('p');
for (const name of Object.keys(frames)) select.add(new Option(name, name));
let index = 0;
function show() {
  const parts = frames[select.value];
  image.src = parts[index];
  counter.textContent = (index + 1) + ' / ' + parts.length;
  index = (index + 1) % parts.length;
}
select.onchange = () => { index = 0; show(); };
show();
setInterval(show, 450);
</script>
''');
}
