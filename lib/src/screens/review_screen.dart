import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../rust/api/vizor.dart';
import '../security/seed_vault.dart';
import '../theme/signer_theme.dart';
import '../util/zec_format.dart';
import 'signature_screen.dart';

class ReviewScreen extends StatefulWidget {
  const ReviewScreen({super.key, required this.review, required this.cbor});
  final BatchReview review;
  final Uint8List cbor;
  @override
  State<ReviewScreen> createState() => _ReviewScreenState();
}

class _ReviewScreenState extends State<ReviewScreen> {
  bool _confirmed = false;
  bool _signing = false;
  String? _error;

  Future<void> _sign() async {
    if (_signing) return;
    setState(() {
      _signing = true;
      _error = null;
    });
    try {
      final signature = await const SeedVault().signBatch(
        widget.cbor,
        widget.review.requestDigest,
      );
      if (!mounted) return;
      Navigator.pushReplacement<void, void>(
        context,
        MaterialPageRoute(
          builder: (_) => SignatureScreen(
            signature: signature,
            approvedTotal: widget.review.visibleOutputTotalZat,
          ),
        ),
      );
    } catch (e) {
      if (mounted) {
        setState(() => _error = vaultErrorMessage(e));
      }
    } finally {
      if (mounted) setState(() => _signing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final review = widget.review;
    final outputs = review.outputs.map((output) {
      final parts = output.split(' zat → ');
      final amount = parts.length == 2 ? BigInt.tryParse(parts.first) : null;
      return (amount: amount, address: amount == null ? output : parts.last);
    }).toList();
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return PopScope(
      canPop: !_signing,
      child: SignerPage(
        header: Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            BackControl(
              icon: Icons.close,
              label: 'Cancel',
              onPressed: _signing ? null : () => Navigator.pop(context),
            ),
            const TestnetBadge(),
          ],
        ),
        footer: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            FilledButton.icon(
              onPressed: _confirmed && !_signing ? _sign : null,
              style: ZignerTheme.goldButton,
              icon: const Icon(Icons.fingerprint_rounded, size: 20),
              label: Text(_signing ? 'Signing request…' : 'Approve and sign'),
            ),
            const SizedBox(height: 10),
            TextButton(
              onPressed: _signing ? null : () => Navigator.pop(context),
              child: const Text("This isn't mine — reject"),
            ),
          ],
        ),
        children: [
          const Eyebrow('Check before you sign'),
          const SizedBox(height: 8),
          Text(
            'Is this the payment you made in Vizor?',
            style: theme.textTheme.displaySmall?.copyWith(
              fontSize: 28,
              height: 34 / 28,
            ),
            textWidthBasis: TextWidthBasis.longestLine,
          ),
          const SizedBox(height: 14),
          SignerCard(
            padding: const EdgeInsets.all(18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Listed outputs', style: theme.textTheme.bodySmall),
                Text.rich(
                  TextSpan(
                    text: formatZec(review.visibleOutputTotalZat)
                        .replaceFirst(' ZEC', ''),
                    children: [
                      TextSpan(
                        text: ' ZEC',
                        style: TextStyle(
                          fontSize: 18,
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                  style: theme.textTheme.displayMedium?.copyWith(
                    fontSize: 40,
                    height: 46 / 40,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  'May include change returning to you. Excludes the network fee.',
                  style: theme.textTheme.bodySmall,
                ),
                const SizedBox(height: 14),
                for (final output in outputs) ...[
                  const Divider(height: 1),
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text('To', style: theme.textTheme.bodySmall),
                              _address(context, output.address),
                            ],
                          ),
                        ),
                        if (output.amount case final amount?)
                          Text(
                            formatZec(amount).replaceFirst(' ZEC', ''),
                            style: const TextStyle(
                              fontFamily: 'GeistMono',
                              fontSize: 15,
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
                const Divider(height: 1),
                const SizedBox(height: 10),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text('Network fee', style: theme.textTheme.bodySmall),
                    const Text(
                      'Unavailable',
                      style: TextStyle(fontFamily: 'GeistMono'),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          SignerCard(
            padding: EdgeInsets.zero,
            child: ListTile(
              dense: true,
              title: const Text('Full addresses & technical details'),
              trailing: const Icon(Icons.chevron_right_rounded, size: 20),
              onTap: _signing
                  ? null
                  : () => Navigator.of(context).push<void>(
                      MaterialPageRoute(
                        builder: (_) => ReviewDetailsScreen(review: review),
                      ),
                    ),
            ),
          ),
          const SizedBox(height: 12),
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            controlAffinity: ListTileControlAffinity.leading,
            value: _confirmed,
            onChanged: _signing
                ? null
                : (value) => setState(() => _confirmed = value ?? false),
            title: const Text(
              'The addresses and amounts match what I entered in Vizor.',
            ),
          ),
          for (final warning in review.warnings.where(
            (warning) => !warning.startsWith('Testnet only.'),
          ))
            QuietNotice(warning, warning: true),
          if (_error case final error?)
            QuietNotice(error, tone: NoticeTone.danger),
        ],
      ),
    );
  }

  Widget _address(BuildContext context, String address) {
    final display = const TextStyle(fontFamily: 'GeistMono', fontSize: 14);
    if (address.length <= 18) return Text(address, style: display);
    final dark = Theme.of(context).brightness == Brightness.dark;
    final highlight = TextStyle(
      backgroundColor: ZignerTheme.goldWell(context),
      color: dark ? const Color(0xFFF6CB5E) : SignerColors.ink,
      fontWeight: FontWeight.w500,
    );
    return Text.rich(
      TextSpan(
        children: [
          TextSpan(text: address.substring(0, 9), style: highlight),
          const TextSpan(text: '…'),
          TextSpan(
            text: address.substring(address.length - 6),
            style: highlight,
          ),
        ],
      ),
      style: display,
    );
  }
}

class ReviewDetailsScreen extends StatelessWidget {
  const ReviewDetailsScreen({super.key, required this.review});

  final BatchReview review;

  @override
  Widget build(BuildContext context) => SignerPage(
    header: Row(
      children: [
        BackControl(onPressed: () => Navigator.pop(context)),
        const Expanded(
          child: Text('Technical details', textAlign: TextAlign.center),
        ),
        const SizedBox(width: 44),
      ],
    ),
    footer: OutlinedButton(
      onPressed: () => Navigator.pop(context),
      child: const Text('Back to review'),
    ),
    children: [
      for (final (index, output) in review.outputs.indexed) ...[
        SignerCard(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          child: _output(context, index + 1, output),
        ),
        const SizedBox(height: 12),
      ],
      SignerCard(
        padding: const EdgeInsets.all(16),
        child: Column(
          children: [
            _detail('Network fee', 'Unavailable'),
            const Divider(),
            _detail(
              'Spends',
              '${review.orchardSpendCount} Orchard · ${review.ironwoodSpendCount} Ironwood',
            ),
            const Divider(),
            _detail('Request ID', review.requestIdHex),
            const Divider(),
            _detail('Fingerprint', review.requestDigest),
          ],
        ),
      ),
      const SizedBox(height: 12),
      Text(
        'Requests with transparent or Sapling outputs are refused, so every output is listed above.',
        style: Theme.of(context).textTheme.bodySmall,
      ),
    ],
  );

  Widget _output(BuildContext context, int index, String output) {
    final separator = output.indexOf(' zat → ');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Eyebrow('Output $index'),
            if (separator >= 0)
              Text(
                '${output.substring(0, separator)} zat',
                style: const TextStyle(fontFamily: 'GeistMono', fontSize: 12),
              ),
          ],
        ),
        const SizedBox(height: 6),
        SelectableText(
          separator < 0
              ? output
              : output.substring(separator + ' zat → '.length),
          style: const TextStyle(
            fontFamily: 'GeistMono',
            fontSize: 12,
            height: 1.5,
          ),
        ),
      ],
    );
  }

  Widget _detail(String label, String value) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Eyebrow(label),
      const SizedBox(height: 6),
      SelectableText(
        value,
        style: const TextStyle(fontFamily: 'GeistMono', fontSize: 12),
      ),
    ],
  );
}
