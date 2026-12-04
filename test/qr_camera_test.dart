import 'package:airgapped_zcash_signer/src/widgets/qr_camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late List<String> calls;
  late List<Object> answers;

  setUp(() {
    calls = [];
    answers = [];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(QrCamera.permissionChannel, (call) async {
      calls.add(call.method);
      if (call.method != 'request') return null;
      final answer = answers.removeAt(0);
      if (answer is PlatformException) throw answer;
      return answer;
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(QrCamera.permissionChannel, null);
  });

  Future<void> pumpCamera(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: QrCamera(onCode: (_) {})),
    ));
    await tester.pumpAndSettle();
  }

  testWidgets('a denied camera can be requested again', (tester) async {
    answers = ['denied', 'blocked'];
    await pumpCamera(tester);
    expect(find.text('Allow camera'), findsOneWidget);
    expect(find.byType(AndroidView), findsNothing);

    await tester.tap(find.text('Allow camera'));
    await tester.pumpAndSettle();
    expect(calls, ['request', 'request']);
    expect(find.text('Open settings'), findsOneWidget);
  });

  testWidgets('a blocked camera offers Settings and another request', (tester) async {
    answers = ['blocked', 'denied'];
    await pumpCamera(tester);
    expect(find.textContaining('then unlock Zigner and scan again'), findsOneWidget);

    await tester.tap(find.text('Open settings'));
    await tester.pumpAndSettle();
    expect(calls, ['request', 'openAppSettings']);

    // Android cannot always tell a dismissed prompt from a blocked one, so asking stays possible.
    await tester.tap(find.text('Ask again'));
    await tester.pumpAndSettle();
    expect(calls, ['request', 'openAppSettings', 'request']);
    expect(find.text('Allow camera'), findsOneWidget);
  });

  testWidgets('a failed permission request is shown as denied', (tester) async {
    answers = [PlatformException(code: 'BUSY')];
    await pumpCamera(tester);
    expect(find.text('Allow camera'), findsOneWidget);
  });
}
