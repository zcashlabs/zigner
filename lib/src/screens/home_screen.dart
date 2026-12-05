import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../rust/api/vizor.dart';
import '../security/seed_vault.dart';
import '../theme/signer_theme.dart';
import '../widgets/connection_status.dart';
import 'account_export_screen.dart';
import 'qr_scanner_screen.dart';
import 'review_screen.dart';
import 'settings_screen.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({
    super.key,
    required this.vaultStatus,
    required this.onLock,
    required this.onErased,
  });
  final VaultStatus vaultStatus;
  final VoidCallback onLock, onErased;
  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  bool _busy = false;
  late VaultStatus _status = widget.vaultStatus;
  Future<void> _scan() async {
    final payload = await Navigator.of(context).push<List<int>>(
      MaterialPageRoute(builder: (_) => const QrScannerScreen()),
    );
    if (payload == null || !mounted) return;
    // One owned snapshot, read-only from here on: the bytes reviewed are the
    // bytes sent for signing.
    final cbor = Uint8List.fromList(payload).asUnmodifiableView();
    setState(() => _busy = true);
    try {
      final review = inspectVizorBatch(cbor: cbor);
      if (!mounted) return;
      await Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (_) => ReviewScreen(
            review: review,
            cbor: cbor,
            changeDetectionStored: _status.changeDetection,
            onTurnOn: _turnOnChangeDetection,
          ),
        ),
      );
      // Signing may have turned change detection off.
      await _refreshStatus();
    } catch (e) {
      if (!mounted) return;
      final retry = await Navigator.of(context).push<bool>(
        MaterialPageRoute(builder: (_) => RequestRejectedScreen(reason: '$e')),
      );
      if (mounted && retry == true) {
        setState(() => _busy = false);
        return _scan();
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Best effort: on failure the chip keeps its last value.
  Future<void> _refreshStatus() async {
    try {
      final status = await const SeedVault().status();
      if (mounted) setState(() => _status = status);
    } catch (_) {}
  }

  Future<void> _turnOnChangeDetection() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(builder: (_) => const ChangeDetectionScreen()),
    );
    await _refreshStatus();
  }

  Future<void> _settings() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => SettingsScreen(
          onLock: widget.onLock,
          onErased: widget.onErased,
          backupChecked: _status.backupChecked,
          version: _status.version,
        ),
      ),
    );
    if (mounted) await _refreshStatus();
  }

  @override
  Widget build(BuildContext context) => DeviceConnections(
    builder: (context, airplane, online, wifi) {
      final offline = airplane == true && online == false;
      final theme = Theme.of(context);
      final dark = theme.brightness == Brightness.dark;
      final status = switch ((airplane, online)) {
        (_, true) => 'Vault online',
        (true, false) => 'Offline vault',
        (false, false) => 'No network connected',
        _ => 'Network status unavailable',
      };
      final indicators = Column(
        children: [
          Wrap(
            alignment: WrapAlignment.center,
            spacing: 8,
            runSpacing: 8,
            children: [
              _SafetyPill(
                _status.backupChecked ? 'Backup checked' : 'Backup unchecked',
                tone: _status.backupChecked
                    ? NoticeTone.success
                    : NoticeTone.neutral,
              ),
              const _SafetyPill('Secure chip'),
            ],
          ),
          if (airplane != null) ...[
            const SizedBox(height: 8),
            _SafetyPill(
              airplane ? 'Airplane mode' : 'Airplane mode off',
              tone: offline ? NoticeTone.success : NoticeTone.caution,
            ),
          ],
        ],
      );
      return SignerPage(
        header: Row(
          children: [
            const Expanded(child: ZignerBrand()),
            BackControl(
              icon: Icons.tune_rounded,
              label: 'Settings',
              onPressed: _busy ? null : _settings,
            ),
          ],
        ),
        footer: dark && offline
            ? const QuietNotice(
                "Test version. Don't use it for real funds.",
                tone: NoticeTone.caution,
              )
            : indicators,
        children: [
          if (online == true || airplane == false) ...[
            _ConnectionWarning(
              headline: online == true
                  ? 'This phone is online.'
                  : 'Airplane mode is off.',
              detail: switch ((online, wifi, airplane)) {
                (true, true, true) =>
                  'Wi-Fi is on. Turn off Wi-Fi to keep your vault offline.',
                (true, true, _) => 'Wi-Fi is on. Turn on airplane mode to keep your vault offline.',
                (true, _, true) => 'Airplane mode is on, but another connection is active, such as Bluetooth tethering or a cable. Turn it off to keep your vault offline.',
                (true, _, _) =>
                  'Turn on airplane mode to keep your vault offline.',
                _ => 'Turn it on to keep your vault offline.',
              },
            ),
            const SizedBox(height: 16),
          ],
          Card(
            margin: EdgeInsets.zero,
            color: SignerColors.ink,
            elevation: 0,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(8),
            ),
            clipBehavior: Clip.antiAlias,
            child: Stack(
              children: [
                if (offline)
                  const Positioned(
                    top: -20,
                    right: -20,
                    child: CustomPaint(
                      size: Size.square(140),
                      painter: _AccountPattern(),
                    ),
                  ),
                Padding(
                  padding: const EdgeInsets.all(20),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Container(
                            width: 7,
                            height: 7,
                            decoration: BoxDecoration(
                              color: offline ? SignerColors.gold : null,
                              border: Border.all(
                                color: SignerColors.gold,
                                width: 1.5,
                              ),
                              shape: BoxShape.circle,
                            ),
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              status.toUpperCase(),
                              style: const TextStyle(
                                fontFamily: 'GeistMono',
                                letterSpacing: 1.1,
                                fontSize: 11,
                                color: SignerColors.gold,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 18),
                      const Text(
                        'Main account',
                        style: TextStyle(
                          fontFamily: 'Lora',
                          fontSize: 28,
                          fontWeight: FontWeight.w400,
                          height: 34 / 28,
                          color: Colors.white,
                        ),
                      ),
                      const SizedBox(height: 4),
                      const Text(
                        'Zcash testnet · Account 0',
                        style: TextStyle(color: Color(0xFFC9C5BB)),
                      ),
                      if (dark && offline) ...[
                        const SizedBox(height: 12),
                        Align(
                          alignment: Alignment.centerLeft,
                          child: indicators,
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          Material(
            color: theme.colorScheme.surface,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(8),
              side: BorderSide(color: theme.colorScheme.onSurface, width: 1.5),
            ),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: _busy ? null : _scan,
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const _ScanTileIcon(),
                        const Icon(Icons.arrow_forward_rounded, size: 22),
                      ],
                    ),
                    const SizedBox(height: 16),
                    Text(
                      _busy ? 'Checking request…' : 'Sign a payment',
                      style: const TextStyle(
                        fontFamily: 'Lora',
                        fontWeight: FontWeight.w400,
                        fontSize: 24,
                        height: 30 / 24,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      online == true
                          ? 'Best done with airplane mode on.'
                          : 'Scan the code Vizor shows you, check it, approve.',
                      style: theme.textTheme.bodySmall?.copyWith(
                        letterSpacing: -.25,
                        fontWeight: FontWeight.w400,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          if (online != true) ...[
            const SizedBox(height: 16),
            SignerCard(
              padding: EdgeInsets.zero,
              child: InkWell(
                onTap: _busy
                    ? null
                    : () => Navigator.of(context).push<void>(
                        MaterialPageRoute(
                          builder: (_) => const AccountExportScreen(),
                        ),
                      ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 14,
                  ),
                  child: Row(
                    children: [
                      _HomeIcon(
                        icon: Icons.qr_code_2_rounded,
                        background: theme.colorScheme.surfaceContainerHighest,
                        foreground: theme.colorScheme.onSurface,
                      ),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Connect Vizor',
                              style: theme.textTheme.titleMedium,
                            ),
                            const SizedBox(height: 2),
                            Text(
                              'Show your account code',
                              style: theme.textTheme.bodySmall,
                            ),
                          ],
                        ),
                      ),
                      Icon(
                        Icons.chevron_right_rounded,
                        size: 18,
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ],
      );
    },
  );
}

class _ScanTileIcon extends StatelessWidget {
  const _ScanTileIcon();

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      color: SignerColors.gold,
      borderRadius: BorderRadius.circular(4),
    ),
    child: const Padding(
      padding: EdgeInsets.all(13),
      child: CustomPaint(size: Size.square(26), painter: _ScanGlyph()),
    ),
  );
}

class _ScanGlyph extends CustomPainter {
  const _ScanGlyph();

  @override
  void paint(Canvas canvas, Size size) {
    canvas.scale(size.width / 24, size.height / 24);
    final path = Path()
      ..moveTo(3, 8)
      ..lineTo(3, 4)
      ..lineTo(7, 4)
      ..moveTo(17, 4)
      ..lineTo(21, 4)
      ..lineTo(21, 8)
      ..moveTo(21, 16)
      ..lineTo(21, 20)
      ..lineTo(17, 20)
      ..moveTo(7, 20)
      ..lineTo(3, 20)
      ..lineTo(3, 16)
      ..moveTo(3, 12)
      ..lineTo(21, 12);
    canvas.drawPath(
      path,
      Paint()
        ..color = SignerColors.ink
        ..strokeWidth = 1.7
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..style = PaintingStyle.stroke,
    );
  }

  @override
  bool shouldRepaint(_ScanGlyph oldDelegate) => false;
}

class _HomeIcon extends StatelessWidget {
  const _HomeIcon({
    required this.icon,
    required this.background,
    required this.foreground,
  });

  final IconData icon;
  final Color background, foreground;

  @override
  Widget build(BuildContext context) => Container(
    width: 36,
    height: 36,
    decoration: BoxDecoration(
      color: background,
      borderRadius: BorderRadius.circular(4),
    ),
    child: Icon(icon, color: foreground, size: 20),
  );
}

class _ConnectionWarning extends StatelessWidget {
  const _ConnectionWarning({required this.headline, required this.detail});

  final String headline, detail;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final foreground = dark ? const Color(0xFFF6CB5E) : const Color(0xFF5E4100);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: ZignerTheme.goldWell(context),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.wifi, size: 18, color: foreground),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text.rich(
                    TextSpan(
                      children: [
                        TextSpan(
                          text: headline,
                          style: const TextStyle(fontWeight: FontWeight.w600),
                        ),
                        TextSpan(text: ' $detail'),
                      ],
                    ),
                    style: TextStyle(
                      color: foreground,
                      fontSize: 13,
                      height: 19 / 13,
                    ),
                  ),
                  const SizedBox(height: 10),
                  const OpenQuickSettings(filled: true),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SafetyPill extends StatelessWidget {
  const _SafetyPill(this.label, {this.tone = NoticeTone.success});

  final String label;
  final NoticeTone tone;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final (fill, ink, border, icon) = switch (tone) {
      NoticeTone.success => (
        dark ? const Color(0xFF16291F) : const Color(0xFFE2EFE6),
        colors.tertiary,
        null,
        Icons.check,
      ),
      NoticeTone.caution => (
        ZignerTheme.goldWell(context),
        dark ? const Color(0xFFF6CB5E) : const Color(0xFF5E4100),
        dark ? const Color(0xFF5C4A17) : const Color(0xFFEED48A),
        Icons.info_outline,
      ),
      _ => (
        colors.surfaceContainerHighest,
        colors.onSurfaceVariant,
        null,
        Icons.info_outline,
      ),
    };
    return Container(
      constraints: const BoxConstraints(minHeight: 32),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: fill,
        borderRadius: BorderRadius.circular(99),
        border: border == null ? null : Border.all(color: border),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: ink),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              label,
              style: TextStyle(
                color: ink,
                fontSize: 12,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _AccountPattern extends CustomPainter {
  const _AccountPattern();

  @override
  void paint(Canvas canvas, Size size) {
    final clip = Path()..addOval(Offset.zero & size);
    canvas.save();
    canvas.clipPath(clip);
    final dot = Paint()..color = SignerColors.gold.withValues(alpha: .35);
    for (var x = 0.0; x < size.width; x += 6) {
      for (var y = 0.0; y < size.height; y += 6) {
        canvas.drawRect(Rect.fromLTWH(x, y, 2, 2), dot);
      }
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_AccountPattern oldDelegate) => false;
}

class RequestRejectedScreen extends StatelessWidget {
  const RequestRejectedScreen({super.key, required this.reason});

  final String reason;

  @override
  Widget build(BuildContext context) => SignerPage(
    header: Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        BackControl(
          icon: Icons.close,
          label: 'Close',
          onPressed: () => Navigator.pop(context),
        ),
        const SignerChip('Nothing signed'),
      ],
    ),
    footer: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        FilledButton(
          onPressed: () => Navigator.pop(context, true),
          child: const Text('Scan again'),
        ),
        const SizedBox(height: 10),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Back to home'),
        ),
      ],
    ),
    children: [
      Align(
        alignment: Alignment.centerLeft,
        child: SizedBox.square(
          dimension: 56,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: Theme.of(context).brightness == Brightness.dark
                  ? const Color(0xFF3B1817)
                  : const Color(0xFFF7E2E0),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Icon(
              Icons.error_outline,
              size: 28,
              color: Theme.of(context).colorScheme.error,
            ),
          ),
        ),
      ),
      const SizedBox(height: 20),
      Text(
        "This code can't be signed.",
        style: Theme.of(context).textTheme.displaySmall,
      ),
      const SizedBox(height: 12),
      Text(
        'Zigner could not review this request. Nothing was signed and your funds are safe.',
        style: Theme.of(context).textTheme.bodyLarge,
      ),
      const SizedBox(height: 20),
      const Eyebrow('Try this'),
      const SizedBox(height: 8),
      const SignerCard(
        padding: EdgeInsets.symmetric(horizontal: 16),
        child: Column(
          children: [
            InfoRow(
              icon: Icons.qr_code_scanner_rounded,
              title: 'Scan the code again',
              detail: 'Hold steady until all parts are read.',
            ),
            Divider(height: 1),
            InfoRow(
              icon: Icons.hub_outlined,
              title: "Check Vizor's network",
              detail: 'Both apps must be on testnet.',
            ),
            Divider(height: 1),
            InfoRow(
              icon: Icons.system_update_outlined,
              title: 'Update both apps',
              detail: 'Older versions may use a different format.',
            ),
          ],
        ),
      ),
      const SizedBox(height: 20),
      SignerCard(
        padding: EdgeInsets.zero,
        child: ExpansionTile(
          title: const Text('Technical details'),
          childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
          children: [
            SelectableText(
              reason,
              style: const TextStyle(fontFamily: 'GeistMono', fontSize: 12),
            ),
          ],
        ),
      ),
    ],
  );
}
