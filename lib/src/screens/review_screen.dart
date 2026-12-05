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
  @override
  Widget build(BuildContext context) {
    final review = widget.review;
    return SignerPage(
      onBack: () => Navigator.pop(context),
      title: 'Take a moment.\nCheck the request.',
      description: 'Only approve a request you intended to make in Vizor.',
      footer: FilledButton.icon(
        onPressed: _confirmed
            ? () => Navigator.push<void>(
                context,
                MaterialPageRoute(
                  builder: (_) =>
                      ConfirmSignScreen(review: review, cbor: widget.cbor),
                ),
              )
            : null,
        icon: const Icon(Icons.arrow_forward_rounded),
        label: const Text('Continue to signing'),
      ),
      children: [
        SignerCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'VISIBLE OUTPUTS',
                style: TextStyle(fontSize: 11, letterSpacing: 1.3),
              ),
              const SizedBox(height: 10),
              Text(
                formatZec(review.visibleOutputTotalZat),
                style: Theme.of(context).textTheme.displaySmall
                    ?.copyWith(color: SignerColors.mint),
              ),
              const SizedBox(height: 14),
              _amountLine(feeLabel(review.transactionCount), review.feeZat),
              const SizedBox(height: 6),
              Text(
                '${review.transactionCount} transaction${review.transactionCount == 1 ? '' : 's'} · Testnet',
                style: const TextStyle(fontSize: 13),
              ),
              const SizedBox(height: 16),
              const Text(
                'Requests with transparent or Sapling outputs are refused, so every output that moves funds is listed below. This total may include your change. The fee is paid on top of it.',
                style: TextStyle(fontSize: 13, height: 1.55),
              ),
            ],
          ),
        ),
        const SizedBox(height: 20),
        for (final (index, label) in outputLabels(
          review.outputs,
          review.transactionCount,
        ).indexed) ...[
          SignerCard(child: _output(label, review.outputs[index])),
          const SizedBox(height: 12),
        ],
        if (review.hiddenZeroValueOutputs > 0) ...[
          QuietNotice(hiddenOutputsNotice(review.hiddenZeroValueOutputs)),
          const SizedBox(height: 12),
        ],
        SignerCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _detail(
                'Spend counts',
                '${review.orchardSpendCount} Orchard · ${review.ironwoodSpendCount} Ironwood',
              ),
              const Divider(height: 32),
              _detail('Request ID', review.requestIdHex, mono: true),
              const Divider(height: 32),
              _detail('Request fingerprint', review.requestDigest, mono: true),
            ],
          ),
        ),
        for (final warning in review.warnings) ...[
          const SizedBox(height: 12),
          QuietNotice(warning, warning: true),
        ],
        const SizedBox(height: 24),
        CheckboxListTile(
          contentPadding: EdgeInsets.zero,
          controlAffinity: ListTileControlAffinity.leading,
          value: _confirmed,
          onChanged: (v) => setState(() => _confirmed = v ?? false),
          title: const Text(
            'I checked each output, its address and the fee.',
            style: TextStyle(fontSize: 14),
          ),
        ),
      ],
    );
  }

  Widget _output(String label, ReviewedOutput output) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(
        label,
        style: const TextStyle(fontSize: 12, color: SignerColors.textMuted),
      ),
      const SizedBox(height: 8),
      Text(
        formatZec(output.valueZat),
        style: const TextStyle(
          color: SignerColors.text,
          fontSize: 16,
          fontWeight: FontWeight.w600,
        ),
      ),
      const SizedBox(height: 6),
      SelectableText(
        output.address,
        style: const TextStyle(
          color: SignerColors.text,
          fontFamily: 'JetBrainsMono',
          fontSize: 14,
          height: 1.6,
        ),
      ),
    ],
  );

  Widget _detail(String label, String value, {bool mono = false}) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(
        label,
        style: const TextStyle(fontSize: 12, color: SignerColors.textMuted),
      ),
      const SizedBox(height: 8),
      SelectableText(
        value,
        style: TextStyle(
          color: SignerColors.text,
          fontFamily: mono ? 'JetBrainsMono' : 'Inter',
          fontSize: 14,
          height: 1.6,
        ),
      ),
    ],
  );
}

/// The labels of the output cards: each output's number within its
/// transaction, its pool and, in a batch, the transaction that holds it.
@visibleForTesting
List<String> outputLabels(List<ReviewedOutput> outputs, int transactionCount) {
  final counts = <int, int>{};
  return [
    for (final output in outputs)
      () {
        final number = counts[output.transaction] =
            (counts[output.transaction] ?? 0) + 1;
        final pool = output.ironwood ? 'Ironwood' : 'Orchard';
        final label = 'Output $number · $pool';
        return transactionCount > 1
            ? 'Transaction ${output.transaction} · $label'
            : label;
      }(),
  ];
}

/// The fee line's label; in a batch the fee covers every transaction.
@visibleForTesting
String feeLabel(int transactionCount) =>
    transactionCount > 1 ? 'Network fee (all transactions)' : 'Network fee';

@visibleForTesting
String hiddenOutputsNotice(int count) => count == 1
    ? '1 zero-value output is hidden. It moves no funds.'
    : '$count zero-value outputs are hidden. They move no funds.';

Widget _amountLine(String label, BigInt zats) => Row(
  mainAxisAlignment: MainAxisAlignment.spaceBetween,
  children: [
    Flexible(child: Text(label, style: const TextStyle(fontSize: 13))),
    const SizedBox(width: 12),
    Text(
      formatZec(zats),
      style: const TextStyle(fontSize: 13, color: SignerColors.text),
    ),
  ],
);

class ConfirmSignScreen extends StatefulWidget {
  const ConfirmSignScreen({
    super.key,
    required this.review,
    required this.cbor,
  });
  final BatchReview review;
  final Uint8List cbor;
  @override
  State<ConfirmSignScreen> createState() => _ConfirmSignScreenState();
}

class _ConfirmSignScreenState extends State<ConfirmSignScreen> {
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
          builder: (_) => SignatureScreen(signature: signature),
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
  Widget build(BuildContext context) => PopScope(
    canPop: !_signing,
    child: SignerPage(
      onBack: _signing ? null : () => Navigator.pop(context),
      title: 'Ready to sign?',
      description: 'Unlock with Android to create signatures for the request you just reviewed.',
      footer: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          FilledButton.icon(
            onPressed: _signing ? null : _sign,
            icon: const Icon(Icons.fingerprint_rounded),
            label: Text(_signing ? 'Signing request…' : 'Unlock to sign'),
          ),
          const SizedBox(height: 8),
          TextButton(
            onPressed: _signing ? null : () => Navigator.pop(context),
            child: const Text('Go back and review'),
          ),
        ],
      ),
      children: [
        const Padding(
          padding: EdgeInsets.all(24),
          child: Icon(
            Icons.fingerprint_rounded,
            color: SignerColors.mint,
            size: 72,
          ),
        ),
        SignerCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'VISIBLE OUTPUTS',
                style: TextStyle(fontSize: 11, letterSpacing: 1),
              ),
              const SizedBox(height: 12),
              Text(
                formatZec(widget.review.visibleOutputTotalZat),
                style: Theme.of(context).textTheme.headlineSmall,
              ),
              const SizedBox(height: 12),
              _amountLine(
                feeLabel(widget.review.transactionCount),
                widget.review.feeZat,
              ),
              const SizedBox(height: 14),
              Text(
                'Request ${widget.review.requestIdHex}',
                style: const TextStyle(
                  fontFamily: 'JetBrainsMono',
                  fontSize: 12,
                  height: 1.6,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 24),
        const QuietNotice(
          'Signing authorizes this request. Vizor still needs to receive the signatures and broadcast the transaction.',
        ),
        if (_error != null) ...[
          const SizedBox(height: 16),
          QuietNotice(_error!, warning: true),
        ],
      ],
    ),
  );
}
