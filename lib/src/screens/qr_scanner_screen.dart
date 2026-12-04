import 'package:flutter/material.dart';
import 'package:airgapped_zcash_signer/src/theme/signer_theme.dart';
import 'package:airgapped_zcash_signer/src/rust/api/vizor.dart';
import 'package:airgapped_zcash_signer/src/widgets/qr_camera.dart';

class QrScannerScreen extends StatefulWidget {
  const QrScannerScreen({super.key});

  @override
  State<QrScannerScreen> createState() => _QrScannerScreenState();
}

class _QrScannerScreenState extends State<QrScannerScreen> {
  int _progress = 0;
  String? _error;
  bool _finishing = false;

  @override
  void initState() {
    super.initState();
    resetVizorScan();
  }

  void _onCode(String payload) {
    if (_finishing) return;
    try {
      final result = receiveVizorUrPart(part_: payload);
      if (!mounted) return;
      setState(() {
        _progress = result.progress.toInt();
        _error = null;
      });
      if (result.complete && result.cbor != null) {
        _finishing = true;
        Navigator.of(context).pop(result.cbor);
      }
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    }
  }

  @override
  void dispose() {
    resetVizorScan();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Theme(
    data: ZignerTheme.build(Brightness.dark)
        .copyWith(scaffoldBackgroundColor: const Color(0xFF141314)),
    child: SignerPage(
      header: Row(
        children: [
          BackControl(
            icon: Icons.close,
            label: 'Close scanner',
            onPressed: () => Navigator.pop(context),
          ),
          const Expanded(child: Center(child: Eyebrow('Camera · Offline'))),
          const SizedBox(width: 44),
        ],
      ),
      footer: Theme(
        data: ZignerTheme.build(Brightness.light),
        child: Builder(
          builder: (context) => DecoratedBox(
            decoration: BoxDecoration(
              color: Theme.of(context).scaffoldBackgroundColor,
              borderRadius: BorderRadius.circular(14),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 22),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Eyebrow(
                          _progress == 0
                              ? 'Waiting for a request'
                              : 'Reading code',
                        ),
                      ),
                      if (_progress > 0)
                        Text(
                          '$_progress%',
                          style: const TextStyle(fontFamily: 'GeistMono'),
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      for (var index = 0; index < 5; index++)
                        Expanded(
                          child: Padding(
                            padding: EdgeInsets.only(right: index == 4 ? 0 : 6),
                            child: LinearProgressIndicator(
                              value: ((_progress - index * 20) / 20).clamp(
                                0.0,
                                1.0,
                              ),
                              minHeight: 4,
                              color: Theme.of(context).colorScheme.onSurface,
                              backgroundColor: Theme.of(context)
                                  .colorScheme
                                  .outline,
                            ),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  Text(
                    'Point at the code in Vizor.',
                    style: Theme.of(context).textTheme.headlineSmall,
                  ),
                  const SizedBox(height: 12),
                  Text(
                    "Hold steady — the code moves. Nothing is signed until you've checked it on the next screen.",
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  if (_error case final error?)
                    ExpansionTile(
                      tilePadding: EdgeInsets.zero,
                      title: const Text('Technical details'),
                      children: [
                        SelectableText(
                          error,
                          style: const TextStyle(
                            fontFamily: 'GeistMono',
                            fontSize: 12,
                          ),
                        ),
                      ],
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
      children: [
        SizedBox(
          height: ((MediaQuery.sizeOf(context).height - 600) * .56)
              .clamp(8, 138)
              .toDouble(),
        ),
        Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 280),
            child: AspectRatio(
              aspectRatio: 1,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  QrCamera(onCode: _onCode),
                  const IgnorePointer(
                    child: CustomPaint(painter: _ScannerFramePainter()),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    ),
  );
}

class _ScannerFramePainter extends CustomPainter {
  const _ScannerFramePainter();
  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = SignerColors.gold
      ..strokeWidth = 4
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.square;
    const corner = 42.0;
    final path = Path()
      ..moveTo(0, corner)
      ..lineTo(0, 0)
      ..lineTo(corner, 0)
      ..moveTo(size.width - corner, 0)
      ..lineTo(size.width, 0)
      ..lineTo(size.width, corner)
      ..moveTo(size.width, size.height - corner)
      ..lineTo(size.width, size.height)
      ..lineTo(size.width - corner, size.height)
      ..moveTo(corner, size.height)
      ..lineTo(0, size.height)
      ..lineTo(0, size.height - corner);
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
