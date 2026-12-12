import 'package:airgapped_zcash_signer/src/widgets/qr_camera.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<String> calls;
  late List<Object> answers;
  late List<int> createdViews;
  late List<String> cameraCalls;
  late Object? Function(MethodCall) camera;
  late List<String> codes;

  MethodChannel cameraChannel(int id) => MethodChannel('${QrCamera.viewType}/$id');

  setUp(() {
    calls = [];
    answers = [];
    createdViews = [];
    cameraCalls = [];
    codes = [];
    camera = (call) => call.method == 'setTorch' ? true : null;
    messenger.setMockMethodCallHandler(QrCamera.permissionChannel, (call) async {
      calls.add(call.method);
      if (call.method != 'request') return null;
      final answer = answers.removeAt(0);
      if (answer is PlatformException) throw answer;
      return answer;
    });
    // Stands in for the Android platform-view host and the native QrCameraView.
    messenger.setMockMethodCallHandler(SystemChannels.platform_views, (call) async {
      final arguments = call.arguments;
      switch (call.method) {
        case 'create':
          final id = (arguments as Map)['id'] as int;
          createdViews.add(id);
          messenger.setMockMethodCallHandler(cameraChannel(id), (call) async {
            cameraCalls.add('${call.method}:${call.arguments}');
            final answer = camera(call);
            if (answer is PlatformException) throw answer;
            return answer;
          });
          return 0;
        case 'resize':
          final size = arguments as Map;
          return {'width': size['width'], 'height': size['height']};
        default:
          return null;
      }
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(QrCamera.permissionChannel, null);
    messenger.setMockMethodCallHandler(SystemChannels.platform_views, null);
    for (final id in createdViews) {
      messenger.setMockMethodCallHandler(cameraChannel(id), null);
    }
  });

  Future<void> pumpCamera(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: QrCamera(onCode: codes.add)),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> fromCamera(WidgetTester tester, String method, [Object? arguments]) async {
    await messenger.handlePlatformMessage(
      cameraChannel(createdViews.last).name,
      const StandardMethodCodec().encodeMethodCall(MethodCall(method, arguments)),
      (_) {},
    );
    await tester.pumpAndSettle();
  }

  group('permission', () {
    testWidgets('a denied camera can be requested again', (tester) async {
      answers = ['denied', 'blocked'];
      await pumpCamera(tester);
      expect(find.text('Allow camera'), findsOneWidget);
      expect(createdViews, isEmpty);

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
  });

  group('camera', () {
    setUp(() => answers = ['granted']);

    testWidgets('starts the camera and passes on each read text', (tester) async {
      await pumpCamera(tester);
      expect(createdViews, hasLength(1));
      expect(cameraCalls, ['start:null']);

      await fromCamera(tester, 'code', 'UR:ZCASH-SIGN-BATCH/1-9/LPBT');
      await fromCamera(tester, 'code', '');
      await fromCamera(tester, 'code', 42);
      await fromCamera(tester, 'code', 'A' * (QrCamera.maxCodeCharacters + 1));
      expect(codes, ['UR:ZCASH-SIGN-BATCH/1-9/LPBT']);
    });

    testWidgets('the light button follows the torch state the camera reports', (tester) async {
      await pumpCamera(tester);
      expect(find.byTooltip('Turn on the light'), findsNothing);
      await fromCamera(tester, 'ready', {'torch': true});

      camera = (call) => call.method == 'setTorch' ? false : null;
      await tester.tap(find.byTooltip('Turn on the light'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('Turn on the light'), findsOneWidget);

      camera = (call) => call.method == 'setTorch' ? true : null;
      await tester.tap(find.byTooltip('Turn on the light'));
      await tester.pumpAndSettle();
      expect(cameraCalls, ['start:null', 'setTorch:true', 'setTorch:true']);
      expect(find.byTooltip('Turn off the light'), findsOneWidget);
    });

    testWidgets('shows a camera issue over the preview until it clears', (tester) async {
      await pumpCamera(tester);
      await fromCamera(tester, 'ready', {'torch': true});
      await fromCamera(tester, 'issue', 'Another app is using the camera. Close it to scan.');
      expect(find.text('Another app is using the camera. Close it to scan.'), findsOneWidget);
      expect(find.byTooltip('Turn on the light'), findsNothing);

      await fromCamera(tester, 'issue');
      expect(find.textContaining('Another app'), findsNothing);
      expect(find.byTooltip('Turn on the light'), findsOneWidget);
    });

    testWidgets('a camera error can be retried with a new camera view', (tester) async {
      await pumpCamera(tester);
      await fromCamera(tester, 'error', 'The camera stopped working.');
      expect(find.text('The camera stopped working.'), findsOneWidget);
      expect(find.byType(AndroidView), findsNothing);

      await tester.tap(find.text('Try again'));
      await tester.pumpAndSettle();
      expect(createdViews, hasLength(2));
      expect(cameraCalls, ['start:null', 'start:null']);
      expect(find.byType(AndroidView), findsOneWidget);
    });

    testWidgets('a camera that cannot start offers a retry', (tester) async {
      camera = (call) => PlatformException(code: 'gone');
      await pumpCamera(tester);
      expect(find.text('The camera could not start.'), findsOneWidget);
      expect(find.text('Try again'), findsOneWidget);
    });
  });
}
