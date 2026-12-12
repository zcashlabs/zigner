import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

/// Live camera preview that reads QR codes on the device with ZXing
/// (see `QrCameraView.kt`). Calls [onCode] once for each newly read text.
///
/// The preview is always square and centred: only the centred square of each
/// camera frame is decoded, so that is all the user is shown.
class QrCamera extends StatefulWidget {
  const QrCamera({super.key, required this.onCode});

  final ValueChanged<String> onCode;

  static const permissionChannel = MethodChannel('org.zcash.zigner/camera_permission');
  static const viewType = 'org.zcash.zigner/qr_camera';
  static const maxCodeCharacters = 4296;

  @override
  State<QrCamera> createState() => _QrCameraState();
}

enum _Access { checking, granted, denied, blocked, failed }

class _QrCameraState extends State<QrCamera> {
  _Access _access = _Access.checking;
  String? _failure;
  String? _issue;
  MethodChannel? _camera;
  bool _hasTorch = false;
  bool _torchOn = false;
  bool _torchPending = false;
  Map<Object?, Object?>? _stats;

  @override
  void initState() {
    super.initState();
    _request();
  }

  @override
  void dispose() {
    _camera?.setMethodCallHandler(null);
    super.dispose();
  }

  Future<void> _request() async {
    setState(() => _access = _Access.checking);
    String? status;
    try {
      status = await QrCamera.permissionChannel.invokeMethod<String>('request');
    } on Exception {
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

  // Opening Settings stops Zigner, which locks the vault; the user unlocks and scans again.
  void _openSettings() => QrCamera.permissionChannel.invokeMethod<void>('openAppSettings');

  void _retry() => setState(() {
    _camera?.setMethodCallHandler(null);
    _camera = null;
    _access = _Access.granted;
    _failure = null;
    _issue = null;
    _hasTorch = false;
    _torchOn = false;
    _torchPending = false;
    _stats = null;
  });

  Future<void> _attach(int id) async {
    _camera?.setMethodCallHandler(null);
    final camera = MethodChannel('${QrCamera.viewType}/$id');
    _camera = camera;
    camera.setMethodCallHandler((call) => _fromCamera(camera, call));
    try {
      await camera.invokeMethod<void>('start');
    } on Exception {
      // The view went away before it started, or the platform side is missing.
      if (mounted && _camera == camera) {
        setState(() {
          _access = _Access.failed;
          _failure = null;
        });
      }
    }
  }

  Future<void> _fromCamera(MethodChannel camera, MethodCall call) async {
    if (!mounted || _camera != camera || _access != _Access.granted) return;
    final arguments = call.arguments;
    switch (call.method) {
      case 'code':
        if (arguments is String &&
            arguments.isNotEmpty &&
            arguments.length <= QrCamera.maxCodeCharacters) {
          widget.onCode(arguments);
        }
      case 'ready':
        if (arguments is Map) {
          setState(() => _hasTorch = arguments['torch'] == true);
        }
      case 'issue':
        setState(() => _issue = arguments is String ? arguments : null);
      case 'stats':
        if (arguments is Map) setState(() => _stats = arguments);
      case 'error':
        setState(() {
          _access = _Access.failed;
          _failure = arguments is String ? arguments : null;
        });
    }
  }

  Future<void> _toggleTorch() async {
    final camera = _camera;
    if (camera == null || _torchPending) return;
    setState(() => _torchPending = true);
    final on = !_torchOn;
    var applied = false;
    try {
      applied = await camera.invokeMethod<bool>('setTorch', on) ?? false;
    } on Exception {
      // Keep the previous torch state when the camera closes.
    } finally {
      if (mounted && _camera == camera) {
        setState(() {
          _torchPending = false;
          if (applied) _torchOn = on;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) =>
      Center(child: AspectRatio(aspectRatio: 1, child: _content(context)));

  Widget _content(BuildContext context) => switch (_access) {
    _Access.checking => ColoredBox(color: Theme.of(context).colorScheme.surface),
    _Access.granted => Stack(
      fit: StackFit.expand,
      children: [
        AndroidView(
          viewType: QrCamera.viewType,
          onPlatformViewCreated: _attach,
          creationParamsCodec: const StandardMessageCodec(),
        ),
        if (_issue != null)
          Positioned.fill(
            child: _Message(
              _issue!,
              background: Theme.of(context).colorScheme.surface.withValues(alpha: 0.85),
            ),
          ),
        if (_hasTorch && _issue == null)
          Positioned(
            right: 12,
            bottom: 12,
            child: IconButton.filledTonal(
              tooltip: _torchOn ? 'Turn off the light' : 'Turn on the light',
              onPressed: _torchPending ? null : _toggleTorch,
              icon: Icon(_torchOn ? Icons.flashlight_off_rounded : Icons.flashlight_on_rounded),
            ),
          ),
        if (kDebugMode && _stats != null)
          Positioned(left: 12, top: 12, child: _Diagnostics(_stats!)),
      ],
    ),
    _Access.denied => _Message(
      'Zigner needs the camera to read signing requests.',
      action: 'Allow camera',
      onPressed: _request,
    ),
    _Access.blocked => _Message(
      'Camera access is off. Allow it in Android Settings, then unlock Zigner and scan again.',
      action: 'Open settings',
      onPressed: _openSettings,
      secondaryAction: 'Ask again',
      onSecondaryPressed: _request,
    ),
    _Access.failed => _Message(
      _failure ?? 'The camera could not start.',
      action: 'Try again',
      onPressed: _retry,
    ),
  };
}

class _Message extends StatelessWidget {
  const _Message(
    this.text, {
    this.action,
    this.onPressed,
    this.secondaryAction,
    this.onSecondaryPressed,
    this.background,
  });

  final String text;
  final String? action;
  final VoidCallback? onPressed;
  final String? secondaryAction;
  final VoidCallback? onSecondaryPressed;
  final Color? background;

  @override
  Widget build(BuildContext context) => ColoredBox(
    color: background ?? Theme.of(context).colorScheme.surface,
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
            if (secondaryAction != null)
              TextButton(onPressed: onSecondaryPressed, child: Text(secondaryAction!)),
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
    String number(String key, int digits) => ((stats[key] as num?) ?? 0).toStringAsFixed(digits);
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
          style: const TextStyle(
            fontSize: 11,
            height: 1.3,
            fontFeatures: [FontFeature.tabularFigures()],
          ),
        ),
      ),
    );
  }
}
