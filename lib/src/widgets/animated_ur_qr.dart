import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:qr_flutter/qr_flutter.dart';

class AnimatedUrQr extends StatefulWidget {
  const AnimatedUrQr({super.key, required this.parts, this.size = 262, this.caption});

  final List<String> parts;
  final double size;
  final String? caption;

  @override
  State<AnimatedUrQr> createState() => _AnimatedUrQrState();
}

class _AnimatedUrQrState extends State<AnimatedUrQr> {
  Timer? _timer;
  int _index = 0;
  bool _visible = false;
  static const _frameInterval = Duration(milliseconds: 450);
  static const _cacheFrames = 8;
  final _encoded = <int, QrCode?>{};

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final visible = TickerMode.valuesOf(context).enabled;
    if (visible != _visible) {
      _visible = visible;
      _start();
    }
  }

  @override
  void didUpdateWidget(covariant AnimatedUrQr oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.parts != widget.parts) {
      _index = 0;
      _encoded.clear();
      _start();
    }
  }

  void _start() {
    _timer?.cancel();
    _timer = null;
    if (!_visible || widget.parts.length <= 1) return;
    _timer = Timer.periodic(_frameInterval, (_) {
      setState(() => _index = (_index + 1) % widget.parts.length);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.parts.isEmpty) return const Text('No QR response is available.');
    final qr = _frame();
    if (qr == null) return const Text('Could not display this QR response.');
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = math.min(widget.size, math.max(0.0, constraints.maxWidth - 36));
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: ColoredBox(
                color: Colors.white,
                child: Padding(
                  padding: const EdgeInsets.all(18),
                  child: QrImageView.withQr(
                    qr: qr,
                    size: size,
                    errorCorrectionLevel: QrErrorCorrectLevel.L,
                    backgroundColor: Colors.white,
                    eyeStyle: const QrEyeStyle(eyeShape: QrEyeShape.square, color: Colors.black),
                    dataModuleStyle: const QrDataModuleStyle(
                      dataModuleShape: QrDataModuleShape.square,
                      color: Colors.black,
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 14),
            Text(
              widget.caption ??
                  (widget.parts.length == 1
                      ? 'Keep this code in view'
                      : 'Animated QR · ${_index + 1} / ${widget.parts.length}'),
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 12),
            ),
          ],
        );
      },
    );
  }

  QrCode? _frame() {
    if (_encoded.containsKey(_index)) return _encoded[_index];
    if (_encoded.length == _cacheFrames) _encoded.remove(_encoded.keys.first);
    final text = widget.parts[_index];
    if (text.isEmpty || text.length > 320) return _encoded[_index] = null;
    final result = QrValidator.validate(data: text, errorCorrectionLevel: QrErrorCorrectLevel.L);
    return _encoded[_index] = result.isValid ? result.qrCode : null;
  }
}
