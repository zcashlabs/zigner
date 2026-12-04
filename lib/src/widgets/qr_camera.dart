import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:airgapped_zcash_signer/src/theme/signer_theme.dart';

/// Live camera preview that reads QR codes on the device with ZXing
/// (see `QrCameraView.kt`). Calls [onCode] once for each newly read text.
class QrCamera extends StatefulWidget {
  const QrCamera({super.key, required this.onCode});

  final ValueChanged<String> onCode;

  @override
  State<QrCamera> createState() => _QrCameraState();
}

enum _Access { checking, granted, denied, blocked, failed }

class _QrCameraState extends State<QrCamera> with WidgetsBindingObserver {
  static const _permission = MethodChannel('org.zcash.zigner/camera_permission');
  static const _viewType = 'org.zcash.zigner/qr_camera';

  _Access _access = _Access.checking;
  String? _failure;
  MethodChannel? _camera;
  bool _hasTorch = false;
  bool _torchOn = false;
  Map<Object?, Object?>? _stats;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _request();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _camera?.setMethodCallHandler(null);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Returning from Android Settings may have granted the permission.
    if (state == AppLifecycleState.resumed &&
        (_access == _Access.denied || _access == _Access.blocked)) {
      _checkStatus();
    }
  }

  Future<void> _checkStatus() async {
    final status = await _permission.invokeMethod<String>('status');
    if (mounted && status == 'granted') setState(() => _access = _Access.granted);
  }

  Future<void> _request() async {
    String? status;
    try {
      status = await _permission.invokeMethod<String>('request');
    } on PlatformException {
      status = null;
    }
    if (!mounted) return;
    setState(() {
      _access = switch (status) {
        'granted' => _Access.granted,
        'blocked' => _Access.blocked,
        _ => _Access.denied,
      };
    });
  }

  void _attach(int id) {
    final camera = MethodChannel('$_viewType/$id');
    camera.setMethodCallHandler(_fromCamera);
    _camera = camera;
    camera.invokeMethod<void>('start');
  }

  Future<void> _fromCamera(MethodCall call) async {
    if (!mounted) return;
    switch (call.method) {
      case 'code':
        final text = call.arguments;
        if (text is String && text.isNotEmpty) widget.onCode(text);
      case 'ready':
        final info = call.arguments as Map<Object?, Object?>;
        setState(() => _hasTorch = info['torch'] == true);
      case 'stats':
        setState(() => _stats = call.arguments as Map<Object?, Object?>);
      case 'error':
        setState(() {
          _access = _Access.failed;
          _failure = call.arguments as String?;
        });
    }
  }

  Future<void> _toggleTorch() async {
    final on = !_torchOn;
    final applied = await _camera?.invokeMethod<bool>('setTorch', on) ?? false;
    if (mounted && applied) setState(() => _torchOn = on);
  }

  @override
  Widget build(BuildContext context) => switch (_access) {
    _Access.checking => const ColoredBox(color: SignerColors.surface),
    _Access.granted => Stack(
      fit: StackFit.expand,
      children: [
        AndroidView(
          viewType: _viewType,
          onPlatformViewCreated: _attach,
          creationParamsCodec: const StandardMessageCodec(),
        ),
        if (_hasTorch)
          Positioned(
            right: 12,
            bottom: 12,
            child: IconButton.filledTonal(
              tooltip: _torchOn ? 'Turn off the light' : 'Turn on the light',
              onPressed: _toggleTorch,
              icon: Icon(_torchOn ? Icons.flashlight_off_rounded : Icons.flashlight_on_rounded),
            ),
          ),
        if (!kReleaseMode && _stats != null)
          Positioned(left: 12, top: 12, child: _Diagnostics(_stats!)),
      ],
    ),
    _Access.denied => _Message(
      'Zigner needs the camera to read signing requests.',
      action: 'Allow camera',
      onPressed: _request,
    ),
    _Access.blocked => _Message(
      'Camera access is off. Allow it in Android Settings, then return to scan.',
      action: 'Open settings',
      onPressed: () => _permission.invokeMethod<void>('openAppSettings'),
    ),
    _Access.failed => _Message(_failure ?? 'The camera could not start.'),
  };
}

class _Message extends StatelessWidget {
  const _Message(this.text, {this.action, this.onPressed});

  final String text;
  final String? action;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => ColoredBox(
    color: SignerColors.surface,
    child: Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(text, textAlign: TextAlign.center),
            if (action != null) ...[
              const SizedBox(height: 16),
              OutlinedButton(onPressed: onPressed, child: Text(action!)),
            ],
          ],
        ),
      ),
    ),
  );
}

/// Debug and profile builds only: how well the reader keeps up, to compare
/// scanning conditions. Profile builds show real-world decode speed.
class _Diagnostics extends StatelessWidget {
  const _Diagnostics(this.stats);

  final Map<Object?, Object?> stats;

  @override
  Widget build(BuildContext context) {
    String number(String key, int digits) =>
        ((stats[key] as num?) ?? 0).toStringAsFixed(digits);
    final readRate = (((stats['readRate'] as num?) ?? 0) * 100).round();
    return DecoratedBox(
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        child: Text(
          '${stats['resolution']} · ${number('fps', 0)} fps\n'
          'read $readRate% of frames\n'
          'decode ${number('avgMs', 0)} ms (max ${number('maxMs', 0)})',
          style: const TextStyle(fontSize: 11, height: 1.3, fontFeatures: [FontFeature.tabularFigures()]),
        ),
      ),
    );
  }
}
