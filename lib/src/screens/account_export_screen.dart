import 'package:flutter/material.dart';

import '../security/seed_vault.dart';
import '../theme/signer_theme.dart';
import '../widgets/animated_ur_qr.dart';

class AccountExportScreen extends StatefulWidget {
  const AccountExportScreen({super.key, this.onDone});

  final VoidCallback? onDone;

  @override
  State<AccountExportScreen> createState() => _AccountExportScreenState();
}

class _AccountExportScreenState extends State<AccountExportScreen> {
  Future<List<String>>? _parts;
  bool _shown = false;

  @override
  void initState() {
    super.initState();
    if (widget.onDone == null) _parts = _load();
  }

  Future<List<String>> _load() async {
    final parts = await const SeedVault().exportAccount();
    if (mounted) setState(() => _shown = parts.isNotEmpty);
    return parts;
  }

  @override
  Widget build(BuildContext context) {
    final done = widget.onDone ?? () => Navigator.pop(context);
    return SignerPage(
      header: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          BackControl(onPressed: done),
          const SignerChip('Wallet ready', tone: NoticeTone.success),
        ],
      ),
      footer: FilledButton(
        onPressed: done,
        child: Text(_shown ? 'Vizor has it — done' : 'I’ll do this later'),
      ),
      children: [
        const Eyebrow('Last step · Connect'),
        const SizedBox(height: 8),
        Text(
          'Show this code to Vizor.',
          style: Theme.of(context).textTheme.displaySmall,
        ),
        const SizedBox(height: 12),
        Text(
          'In Vizor on your computer, choose Add account → Air-gapped signer and point its camera here.',
          style: Theme.of(context).textTheme.bodyLarge,
        ),
        const SizedBox(height: 20),
        FutureBuilder<List<String>>(
          future: _parts,
          builder: (context, snapshot) {
            if (snapshot.hasData) {
              return Center(
                child: AnimatedUrQr(
                  parts: snapshot.data!,
                  size: 228,
                  caption: 'Moving code · keep it in view',
                ),
              );
            }
            if (snapshot.connectionState == ConnectionState.waiting) {
              return const Padding(
                padding: EdgeInsets.all(48),
                child: Center(child: CircularProgressIndicator()),
              );
            }
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (snapshot.hasError) ...[
                  QuietNotice(
                    vaultErrorMessage(snapshot.error!),
                    tone: NoticeTone.danger,
                  ),
                  const SizedBox(height: 12),
                ],
                OutlinedButton(
                  onPressed: () {
                    final parts = _load();
                    setState(() {
                      _parts = parts;
                    });
                  },
                  child: Text(
                    snapshot.hasError ? 'Try again' : 'Show account code',
                  ),
                ),
              ],
            );
          },
        ),
        const SizedBox(height: 20),
        const QuietNotice(
          "This lets Vizor see your balance and prepare payments. It can't spend — only this phone can.",
        ),
      ],
    );
  }
}
