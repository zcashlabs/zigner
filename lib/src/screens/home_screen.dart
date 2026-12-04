import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../rust/api/vizor.dart';
import '../security/seed_vault.dart';
import '../theme/signer_theme.dart';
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
        builder: (_) =>
            SettingsScreen(onLock: widget.onLock, onErased: widget.onErased),
      ),
    );
    if (mounted) {
      final status = await const SeedVault().status();
      if (mounted) setState(() => _status = status);
    }
  }

  @override
  Widget build(BuildContext context) => SignerPage(
    header: Row(
      children: [
        const Expanded(child: ZignerBrand()),
        IconButton(
          onPressed: _busy ? null : _settings,
          tooltip: 'Settings',
          icon: const Icon(Icons.settings_outlined),
        ),
      ],
    ),
    title: 'All quiet.\nReady when you are.',
    description:
        'Check every payment here before your signature leaves this phone.',
    children: [
      const Row(
        children: [
          Icon(Icons.key_outlined, size: 16, color: SignerColors.mint),
          SizedBox(width: 8),
          Text('Main account', style: TextStyle(fontSize: 14)),
          Spacer(),
          TestnetBadge(),
        ],
      ),
      const SizedBox(height: 28),
      Material(
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(24),
          side: BorderSide(color: SignerColors.mint.withValues(alpha: .4)),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: _busy ? null : _scan,
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Icon(
                  Icons.qr_code_scanner_rounded,
                  color: SignerColors.mint,
                  size: 40,
                ),
                const SizedBox(height: 28),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        _busy ? 'Checking request…' : 'Scan a request',
                        style: Theme.of(context).textTheme.headlineSmall
                            ?.copyWith(fontSize: 22),
                      ),
                    ),
                    const Icon(
                      Icons.arrow_forward_rounded,
                      color: SignerColors.mint,
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                const Text(
                  'Point this phone at the animated QR in Vizor.',
                  style: TextStyle(fontSize: 14, height: 1.6),
                ),
              ],
            ),
          ),
        ),
      ),
      const SizedBox(height: 16),
      OutlinedButton.icon(
        onPressed: _busy
            ? null
            : () => Navigator.of(context).push<void>(
                MaterialPageRoute(builder: (_) => const AccountExportScreen()),
              ),
        icon: const Icon(Icons.qr_code_2_rounded),
        label: const Text('Show account QR'),
      ),
      const SizedBox(height: 36),
      const Text(
        'THIS PHONE',
        style: TextStyle(
          fontSize: 11,
          letterSpacing: 1.4,
          fontWeight: FontWeight.w600,
        ),
      ),
      const SizedBox(height: 14),
      Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          _chip(
            _status.internetPermission
                ? Icons.developer_mode
                : Icons.wifi_off_rounded,
            _status.internetPermission
                ? 'Dev connection'
                : 'No network permission',
            warning: _status.internetPermission,
          ),
          _chip(
            Icons.memory_rounded,
            _status.protection == 'strongbox'
                ? 'StrongBox key'
                : 'Hardware key',
          ),
          _chip(
            _status.backupChecked
                ? Icons.check_circle_outline
                : Icons.edit_note_rounded,
            _status.backupChecked ? 'Backup checked' : 'Backup not checked',
            warning: !_status.backupChecked,
          ),
        ],
      ),
      const SizedBox(height: 24),
      const QuietNotice(
        'Early testnet prototype. Don’t use it for real funds.',
        warning: true,
      ),
    ],
  );
  Widget _chip(IconData icon, String label, {bool warning = false}) =>
      Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: warning
              ? Theme.of(context).colorScheme.surfaceContainerHighest
              : Theme.of(context).colorScheme.surface,
          borderRadius: BorderRadius.circular(99),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: 16,
              color: warning ? SignerColors.gold : SignerColors.mint,
            ),
            const SizedBox(width: 7),
            Text(
              label,
              style: TextStyle(
                fontSize: 11,
                color: warning
                    ? SignerColors.gold
                    : Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      );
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
