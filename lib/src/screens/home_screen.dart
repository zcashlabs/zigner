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
          builder: (_) => ReviewScreen(review: review, cbor: cbor),
        ),
      );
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
    if (mounted) {
      final status = await const SeedVault().status();
      if (mounted) setState(() => _status = status);
    }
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
      final indicators = Wrap(
        alignment: WrapAlignment.center,
        spacing: 6,
        runSpacing: 8,
        children: [
          SignerChip(
            _status.backupChecked ? 'Backup checked' : 'Backup unchecked',
            tone: _status.backupChecked
                ? NoticeTone.success
                : NoticeTone.neutral,
          ),
          const SignerChip('Secure chip', tone: NoticeTone.success),
          if (airplane != null)
            SignerChip(
              airplane ? 'Airplane mode' : 'Airplane mode off',
              tone: offline ? NoticeTone.success : NoticeTone.caution,
            ),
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
            QuietNotice(
              online == true
                  ? wifi == true
                        ? 'This phone is online. Wi-Fi is on. Turn on airplane mode and turn off Wi-Fi to keep your vault offline.'
                        : 'This phone is online. Turn on airplane mode to keep your vault offline.'
                  : 'Airplane mode is off. Turn it on to keep your vault offline.',
              tone: NoticeTone.caution,
            ),
            const OpenQuickSettings(),
            const SizedBox(height: 10),
          ],
          Card(
            margin: EdgeInsets.zero,
            color: dark ? const Color(0xFF252324) : SignerColors.ink,
            elevation: 0,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(8),
            ),
            clipBehavior: Clip.antiAlias,
            child: Stack(
              children: [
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
                      Text(
                        status.toUpperCase(),
                        style: TextStyle(
                          fontFamily: 'GeistMono',
                          letterSpacing: 1.1,
                          fontSize: 11,
                          color: online == true
                              ? const Color(0xFFF2807B)
                              : SignerColors.gold,
                        ),
                      ),
                      const SizedBox(height: 18),
                      Text(
                        'Main account',
                        style: theme.textTheme.headlineSmall?.copyWith(
                          color: const Color(0xFFF3F1EC),
                          fontSize: 28,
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
          SignerCard(
            padding: EdgeInsets.zero,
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
                        DecoratedBox(
                          decoration: BoxDecoration(
                            color: SignerColors.gold,
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: const Padding(
                            padding: EdgeInsets.all(12),
                            child: Icon(
                              Icons.qr_code_scanner_rounded,
                              size: 26,
                              color: SignerColors.ink,
                            ),
                          ),
                        ),
                        const Icon(Icons.arrow_forward_rounded, size: 22),
                      ],
                    ),
                    const SizedBox(height: 16),
                    Text(
                      _busy ? 'Checking request…' : 'Sign a payment',
                      style: theme.textTheme.headlineSmall?.copyWith(
                        fontSize: 24,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      online == true
                          ? 'Best done with airplane mode on.'
                          : 'Scan the code Vizor shows you, check it, approve.',
                      style: theme.textTheme.bodySmall,
                    ),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(height: 16),
          SignerCard(
            padding: EdgeInsets.zero,
            child: ListTile(
              onTap: _busy
                  ? null
                  : () => Navigator.of(context).push<void>(
                      MaterialPageRoute(
                        builder: (_) => const AccountExportScreen(),
                      ),
                    ),
              leading: const Icon(Icons.qr_code_2_rounded),
              title: const Text('Connect Vizor'),
              subtitle: const Text('Show your account code'),
              trailing: const Icon(Icons.chevron_right_rounded, size: 20),
            ),
          ),
        ],
      );
    },
  );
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
