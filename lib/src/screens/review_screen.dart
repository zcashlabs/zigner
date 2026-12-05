import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../rust/api/vizor.dart';
import '../security/seed_vault.dart';
import '../theme/signer_theme.dart';
import '../util/zec_format.dart';
import 'home_screen.dart' show RequestRejectedScreen;
import 'signature_screen.dart';

class ReviewScreen extends StatefulWidget {
  const ReviewScreen({
    super.key,
    required this.review,
    required this.cbor,
    this.changeDetectionStored = false,
    this.onTurnOn,
  });
  final BatchReview review;
  final Uint8List cbor;

  /// Whether the phone stores change-detection keys. With an unlabelled
  /// review it means the session's keys were wiped, not that detection is off.
  final bool changeDetectionStored;

  /// Opens the repair flow from the unlabelled review's notice.
  final VoidCallback? onTurnOn;
  @override
  State<ReviewScreen> createState() => _ReviewScreenState();
}

class _ReviewScreenState extends State<ReviewScreen> {
  bool _confirmed = false;
  @override
  Widget build(BuildContext context) {
    final review = widget.review;
    final labels = outputLabels(review.outputs, review.transactionCount);
    final indexed = [
      for (final (i, o) in review.outputs.indexed) (labels[i], o),
    ];
    List<(String, ReviewedOutput)> ofKind(OutputKind kind) => [
      for (final e in indexed)
        if (e.$2.kind == kind) e,
    ];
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
              Text(
                summaryHeading(review),
                style: const TextStyle(fontSize: 11, letterSpacing: 1.3),
              ),
              const SizedBox(height: 10),
              Text(
                formatZec(headlineZat(review)),
                style: Theme.of(context).textTheme.displaySmall
                    ?.copyWith(color: SignerColors.mint),
              ),
              const SizedBox(height: 14),
              _amountLine(feeLabel(review.transactionCount), review.feeZat),
              if (review.labelled) ...[
                const SizedBox(height: 6),
                _amountLine('Change back to you', review.changeTotalZat),
                if (review.ownAddressTotalZat > BigInt.zero) ...[
                  const SizedBox(height: 6),
                  _amountLine(
                    'To your own addresses',
                    review.ownAddressTotalZat,
                  ),
                ],
              ],
              const SizedBox(height: 6),
              Text(
                '${review.transactionCount} transaction${review.transactionCount == 1 ? '' : 's'} · Testnet',
                style: const TextStyle(fontSize: 13),
              ),
              const SizedBox(height: 16),
              Text(
                summaryBody(review),
                style: const TextStyle(fontSize: 13, height: 1.55),
              ),
            ],
          ),
        ),
        const SizedBox(height: 20),
        if (review.labelled) ...[
          ..._section('Sent to others', null, ofKind(OutputKind.sentToOthers)),
          ..._section(
            'To your own addresses',
            'These addresses belong to this signer’s account.',
            ofKind(OutputKind.ownAddress),
          ),
          ..._section(
            'Change',
            'Returns to this account’s change key.',
            ofKind(OutputKind.change),
          ),
        ] else ...[
          _unlabelledNotice(),
          const SizedBox(height: 16),
          for (final (label, output) in indexed) ...[
            SignerCard(child: _output(label, output)),
            const SizedBox(height: 12),
          ],
        ],
        if (review.hiddenZeroValueOutputs > 0) ...[
          QuietNotice(hiddenOutputsNotice(review.hiddenZeroValueOutputs)),
          const SizedBox(height: 12),
        ],
        if (review.labelled) ...[
          const QuietNotice(otherWalletNote),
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
          title: Text(
            confirmationLabel(review),
            style: const TextStyle(fontSize: 14),
          ),
        ),
      ],
    );
  }

  Widget _unlabelledNotice() {
    final wiped = widget.changeDetectionStored;
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 12, 8, 12),
      decoration: BoxDecoration(
        color: SignerColors.goldSoft,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        children: [
          const Icon(Icons.info_outline, size: 20, color: SignerColors.gold),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              wiped ? sessionWipedNotice : detectionOffNotice,
              style: const TextStyle(fontSize: 13, height: 1.5),
            ),
          ),
          if (!wiped && widget.onTurnOn != null)
            TextButton(
              onPressed: () {
                Navigator.pop(context);
                widget.onTurnOn!();
              },
              child: const Text('Turn it on'),
            ),
        ],
      ),
    );
  }

  List<Widget> _section(
    String title,
    String? caption,
    List<(String, ReviewedOutput)> outputs,
  ) => outputs.isEmpty
      ? const []
      : [
          Text(title, style: Theme.of(context).textTheme.titleMedium),
          if (caption != null) ...[
            const SizedBox(height: 4),
            Text(caption, style: const TextStyle(fontSize: 13)),
          ],
          const SizedBox(height: 10),
          for (final (label, output) in outputs) ...[
            SignerCard(child: _output(label, output)),
            const SizedBox(height: 12),
          ],
          const SizedBox(height: 8),
        ];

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

/// The summary card's heading.
@visibleForTesting
String summaryHeading(BatchReview review) => !review.labelled
    ? 'ALL OUTPUTS · NOT LABELLED'
    : review.sentTotalZat > BigInt.zero
    ? 'YOU SEND'
    : review.highFee
    // Never reassure when the fee itself is the cost.
    ? 'YOU SEND NOTHING · YOU PAY A HIGH FEE'
    : 'NOTHING LEAVES YOUR ACCOUNT';

/// The amount in the summary: what leaves the account when labelled, every
/// visible output otherwise.
@visibleForTesting
BigInt headlineZat(BatchReview review) => !review.labelled
    ? review.visibleOutputTotalZat
    : review.sentTotalZat == BigInt.zero && review.highFee
    ? review.feeZat
    : review.sentTotalZat;

@visibleForTesting
String summaryBody(BatchReview review) => !review.labelled
    ? 'Change detection is off, so Zigner cannot tell your change from money you send. This total may include your change. Check each address yourself.'
    : review.sentTotalZat > BigInt.zero
    ? 'Zigner checked every address against this signer’s own keys. Only the amount above goes to someone else.'
    : review.highFee
    ? 'No output pays anyone else, but the amount above leaves your account as the network fee. It is unusually high.'
    : 'This request only moves funds between your own addresses and pays the fee.';

@visibleForTesting
String confirmationLabel(BatchReview review) => review.labelled
    ? 'I checked the amount sent, each recipient and the fee.'
    : 'I checked each output and understand that change is not labelled.';

const detectionOffNotice = 'Change detection is off on this phone.';
const sessionWipedNotice = 'Lock and unlock Zigner to label your change.';
const otherWalletNote =
    'An address that is yours in another wallet or another account is shown as sent.';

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
        widget.review.reviewDigest,
      );
      if (!mounted) return;
      Navigator.pushReplacement<void, void>(
        context,
        MaterialPageRoute(
          builder: (_) => SignatureScreen(signature: signature),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      final message = vaultErrorMessage(e);
      if (message == reviewLabelsRefused) {
        // The labels on the review were wrong: never return to it.
        final navigator = Navigator.of(context)..popUntil((r) => r.isFirst);
        unawaited(
          navigator.push<void>(
            MaterialPageRoute(
              builder: (_) => RequestRejectedScreen(reason: message),
            ),
          ),
        );
        return;
      }
      setState(() => _error = message);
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
              Text(
                summaryHeading(widget.review),
                style: const TextStyle(fontSize: 11, letterSpacing: 1),
              ),
              const SizedBox(height: 12),
              Text(
                formatZec(headlineZat(widget.review)),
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
