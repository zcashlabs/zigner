import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../rust/api/vizor.dart';
import '../security/seed_vault.dart';
import '../theme/signer_theme.dart';
import '../util/zec_format.dart';
import 'home_screen.dart' show RequestRejectedScreen;
import 'signature_screen.dart';

/// Checks a Vizor request before signing it: what leaves the account, where
/// it goes and the fee. Approving signs on this screen.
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
  bool _signing = false;
  String? _error;

  Future<void> _sign() async {
    if (_signing) return;
    setState(() {
      _signing = true;
      _error = null;
    });
    try {
      final review = widget.review;
      final signature = await const SeedVault().signBatch(
        widget.cbor,
        review.requestDigest,
        review.reviewDigest,
      );
      if (!mounted) return;
      Navigator.pushReplacement<void, void>(
        context,
        MaterialPageRoute(
          builder: (_) => SignatureScreen(
            signature: signature,
            approvedTotal: review.labelled && review.sentTotalZat > BigInt.zero
                ? review.sentTotalZat
                : null,
          ),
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
  Widget build(BuildContext context) {
    final review = widget.review;
    final theme = Theme.of(context);
    final labels = outputLabels(review.outputs, review.transactionCount);
    // Labelled: only money that leaves the account is listed here; change and
    // own addresses are in the full details. Unlabelled: every output.
    final listed = [
      for (final (i, output) in review.outputs.indexed)
        if (!review.labelled || output.kind == OutputKind.sentToOthers)
          (labels[i], output),
    ];
    // Outputs that stay in the account are shown here only for their memo:
    // every memo in the request is read before signing.
    final ownMemos = [
      if (review.labelled)
        for (final output in review.outputs)
          if (output.kind != OutputKind.sentToOthers &&
              output.memoKind != MemoKind.none)
            output,
    ];
    final body = summaryBody(review);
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
          ),
          const SizedBox(height: 14),
          if (!review.labelled) ...[
            _unlabelledNotice(),
            const SizedBox(height: 14),
          ],
          SignerCard(
            padding: const EdgeInsets.fromLTRB(18, 18, 18, 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(summaryHeading(review), style: theme.textTheme.bodySmall),
                const SizedBox(height: 4),
                ZecAmount(headlineZat(review)),
                if (body != null) ...[
                  const SizedBox(height: 8),
                  Text(body, style: theme.textTheme.bodySmall),
                ],
                for (final (label, output) in listed) ...[
                  const SizedBox(height: 14),
                  _AddressWell(
                    caption: review.labelled
                        ? review.transactionCount > 1
                              ? 'Transaction ${output.transaction} · to this address'
                              : 'To this address'
                        : label,
                    // One recipient: its amount is the headline above.
                    amount: listed.length > 1 ? output.valueZat : null,
                    address: output.address,
                    memoKind: output.memoKind,
                    memo: output.memo,
                  ),
                ],
                for (final output in ownMemos) ...[
                  const SizedBox(height: 14),
                  _AddressWell(
                    caption: ownMemoCaption(output, review.transactionCount),
                    amount: output.valueZat,
                    address: output.address,
                    memoKind: output.memoKind,
                    memo: output.memo,
                  ),
                ],
                const SizedBox(height: 14),
                const Divider(height: 1),
                _KeyValue(
                  feeLabel(review.transactionCount),
                  formatZec(review.feeZat),
                ),
                if (review.labelled) ...[
                  const Divider(height: 1),
                  _KeyValue(
                    'Total cost',
                    formatZec(review.sentTotalZat + review.feeZat),
                    strong: true,
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 14),
          SignerCard(
            padding: EdgeInsets.zero,
            child: ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 16),
              title: Text('Full details', style: theme.textTheme.titleMedium),
              trailing: Icon(
                Icons.chevron_right_rounded,
                size: 20,
                color: theme.colorScheme.onSurfaceVariant,
              ),
              onTap: _signing
                  ? null
                  : () => Navigator.of(context).push<void>(
                      MaterialPageRoute(
                        builder: (_) => ReviewDetailsScreen(review: review),
                      ),
                    ),
            ),
          ),
          for (final warning in review.warnings.where(
            (warning) => !warning.startsWith('Testnet only.'),
          )) ...[
            const SizedBox(height: 12),
            QuietNotice(warning, warning: true),
          ],
          const SizedBox(height: 8),
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            controlAffinity: ListTileControlAffinity.leading,
            value: _confirmed,
            onChanged: _signing
                ? null
                : (value) => setState(() => _confirmed = value ?? false),
            title: Text(
              confirmationLabel(review),
              style: theme.textTheme.bodyLarge,
            ),
          ),
          if (_error case final error?) ...[
            const SizedBox(height: 8),
            QuietNotice(error, tone: NoticeTone.danger),
          ],
        ],
      ),
    );
  }

  Widget _unlabelledNotice() {
    final wiped = widget.changeDetectionStored;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final foreground = dark ? const Color(0xFFF6CB5E) : const Color(0xFF5E4100);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: ZignerTheme.goldWell(context),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 8, 6, 8),
        child: Row(
          children: [
            Icon(Icons.info_outline, size: 18, color: foreground),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                wiped ? sessionWipedNotice : detectionOffNotice,
                style: TextStyle(fontSize: 13, height: 1.4, color: foreground),
              ),
            ),
            if (!wiped && widget.onTurnOn != null)
              TextButton(
                onPressed: _signing
                    ? null
                    : () {
                        Navigator.pop(context);
                        widget.onTurnOn!();
                      },
                style: TextButton.styleFrom(foregroundColor: foreground),
                child: const Text('Turn it on'),
              ),
          ],
        ),
      ),
    );
  }
}

/// Where every zatoshi of the request goes: each output, the fee, and the
/// request's identifiers.
class ReviewDetailsScreen extends StatelessWidget {
  const ReviewDetailsScreen({super.key, required this.review});

  final BatchReview review;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final shares = reviewShares(review, Theme.of(context).brightness);
    final spent = review.visibleOutputTotalZat + review.feeZat;
    final ways = shares.length;
    return SignerPage(
      header: Row(
        children: [
          BackControl(onPressed: () => Navigator.pop(context)),
          Expanded(
            child: Text(
              'Full details',
              textAlign: TextAlign.center,
              style: theme.textTheme.titleMedium,
            ),
          ),
          const SizedBox(width: 44),
        ],
      ),
      footer: OutlinedButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Back to review'),
      ),
      children: [
        Text(
          'Where your ZEC goes',
          style: theme.textTheme.displaySmall?.copyWith(
            fontSize: 26,
            height: 32 / 26,
          ),
        ),
        const SizedBox(height: 6),
        Text.rich(
          TextSpan(
            children: [
              const TextSpan(text: 'Uses '),
              TextSpan(
                text: formatZec(spent),
                style: TextStyle(
                  color: theme.colorScheme.onSurface,
                  fontWeight: FontWeight.w500,
                ),
              ),
              TextSpan(
                text: ways > 1
                    ? ' from your wallet, split ${_count(ways)} ways.'
                    : ' from your wallet.',
              ),
            ],
          ),
          style: theme.textTheme.bodyLarge,
        ),
        const SizedBox(height: 14),
        _ShareBar(shares),
        const SizedBox(height: 14),
        SignerCard(
          padding: EdgeInsets.zero,
          child: Column(
            children: [
              for (final (i, share) in shares.indexed) ...[
                if (i > 0) const Divider(height: 1),
                _ShareRow(share),
              ],
            ],
          ),
        ),
        if (review.labelled) ...[
          const SizedBox(height: 12),
          const QuietNotice(otherWalletNote),
        ],
        const SizedBox(height: 12),
        SignerCard(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
          child: Column(
            children: [
              _KeyValue(
                'Spends',
                '${review.orchardSpendCount} Orchard · ${review.ironwoodSpendCount} Ironwood',
                mono: false,
              ),
              const Divider(height: 1),
              _StackedValue('Request ID', review.requestIdHex),
              const Divider(height: 1),
              _StackedValue('Fingerprint', review.requestDigest),
            ],
          ),
        ),
      ],
    );
  }

  static String _count(int n) => switch (n) {
    2 => 'two',
    3 => 'three',
    4 => 'four',
    5 => 'five',
    6 => 'six',
    7 => 'seven',
    8 => 'eight',
    9 => 'nine',
    _ => '$n',
  };
}

/// One part of where the request's funds go, as listed in the full details.
@visibleForTesting
class ReviewShare {
  const ReviewShare({
    required this.title,
    required this.zats,
    required this.color,
    this.label,
    this.caption,
    this.address,
    this.highlightAddress = false,
    this.positive = false,
  });
  final String title;
  final BigInt zats;
  final Color color;

  /// The output's number and pool, when it helps tell outputs apart.
  final String? label;
  final String? caption;
  final String? address;
  final bool highlightAddress;

  /// Returns to this account.
  final bool positive;
}

/// The rows of the full details, in the order the bar shows them: money that
/// leaves, own addresses, the fee, then change.
@visibleForTesting
List<ReviewShare> reviewShares(BatchReview review, Brightness brightness) {
  final dark = brightness == Brightness.dark;
  final ink = dark ? const Color(0xFFF3F1EC) : SignerColors.ink;
  final own = dark ? const Color(0xFF8FA9D6) : const Color(0xFF3D5F94);
  final change = dark ? const Color(0xFF6FCB98) : const Color(0xFF7FB896);
  final neutral = dark ? const Color(0xFF7A7570) : const Color(0xFFA39E97);
  final labels = outputLabels(review.outputs, review.transactionCount);
  final showLabel = !review.labelled || review.transactionCount > 1;
  final sent = review.outputs
      .where((o) => o.kind == OutputKind.sentToOthers)
      .length;
  var receiver = 0;
  ReviewShare output(int i, ReviewedOutput o) => switch (o.kind) {
    OutputKind.sentToOthers => ReviewShare(
      title: sent == 1 ? 'To the receiver' : 'To receiver ${++receiver}',
      zats: o.valueZat,
      color: ink,
      label: showLabel ? labels[i] : null,
      address: o.address,
      highlightAddress: true,
    ),
    OutputKind.ownAddress => ReviewShare(
      title: 'To your own address',
      zats: o.valueZat,
      color: own,
      label: showLabel ? labels[i] : null,
      caption: 'This address belongs to this signer’s account.',
      address: o.address,
      highlightAddress: true,
    ),
    OutputKind.change => ReviewShare(
      title: 'Comes back to you',
      zats: o.valueZat,
      color: change,
      label: showLabel ? labels[i] : null,
      caption: 'Like getting change from a large note. It returns to this same wallet.',
      address: o.address,
      positive: true,
    ),
    OutputKind.unlabelled => ReviewShare(
      title: labels[i],
      zats: o.valueZat,
      color: neutral,
      address: o.address,
      highlightAddress: true,
    ),
  };
  final indexed = review.outputs.indexed.toList();
  Iterable<ReviewShare> ofKind(OutputKind kind) => [
    for (final (i, o) in indexed)
      if (o.kind == kind) output(i, o),
  ];
  return [
    ...ofKind(OutputKind.sentToOthers),
    ...ofKind(OutputKind.unlabelled),
    ...ofKind(OutputKind.ownAddress),
    ReviewShare(
      title: feeLabel(review.transactionCount),
      zats: review.feeZat,
      color: SignerColors.gold,
      caption: 'Paid to the Zcash network to process it.',
    ),
    ...ofKind(OutputKind.change),
  ];
}

/// The labels of the outputs: each output's number within its transaction,
/// its pool and, in a batch, the transaction that holds it.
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

/// The caption of an output that stays in the account, shown for its memo.
@visibleForTesting
String ownMemoCaption(ReviewedOutput output, int transactionCount) {
  final what = output.kind == OutputKind.change
      ? 'Change back to you'
      : 'To your own address';
  return transactionCount > 1
      ? 'Transaction ${output.transaction} · $what'
      : what;
}

/// The words above the summary's amount.
@visibleForTesting
String summaryHeading(BatchReview review) => !review.labelled
    ? 'All outputs, change included'
    : review.sentTotalZat > BigInt.zero
    ? 'You’re sending'
    : review.highFee
    // Never reassure when the fee itself is the cost.
    ? 'You send nothing, but pay a high fee'
    : 'Nothing leaves your account';

/// The amount in the summary: what leaves the account when labelled, every
/// visible output otherwise.
@visibleForTesting
BigInt headlineZat(BatchReview review) => !review.labelled
    ? review.visibleOutputTotalZat
    : review.sentTotalZat == BigInt.zero && review.highFee
    ? review.feeZat
    : review.sentTotalZat;

/// Explains the summary's amount, except in the plain case of a payment.
@visibleForTesting
String? summaryBody(BatchReview review) => !review.labelled
    ? 'Zigner cannot tell your change from money you send, so this total may include change. Check each address yourself.'
    : review.sentTotalZat > BigInt.zero
    ? null
    : review.highFee
    ? 'No output pays anyone else, but the amount above leaves your account as the network fee. It is unusually high.'
    : 'This request only moves funds between your own addresses and pays the fee.';

@visibleForTesting
String confirmationLabel(BatchReview review) {
  if (!review.labelled) {
    return 'I checked each output and understand that change is not labelled.';
  }
  final recipients = review.outputs
      .where((o) => o.kind == OutputKind.sentToOthers)
      .length;
  return switch (recipients) {
    0 => 'I checked where the funds go and the fee.',
    1 => 'The address and amount match what I entered in Vizor.',
    _ => 'The addresses and amounts match what I entered in Vizor.',
  };
}

const detectionOffNotice = 'Change detection is off on this phone.';
const sessionWipedNotice = 'Lock and unlock Zigner to label your change.';
const otherWalletNote =
    'An address that is yours in another wallet or another account is shown as sent.';

/// `250,000 zat`.
@visibleForTesting
String formatZat(BigInt zats) {
  final digits = zats.abs().toString();
  final grouped = digits.replaceAllMapped(
    RegExp(r'\B(?=(\d{3})+$)'),
    (_) => ',',
  );
  return '${zats.isNegative ? '-' : ''}$grouped zat';
}

/// A large ZEC amount: the number in display type, the unit smaller.
class ZecAmount extends StatelessWidget {
  const ZecAmount(this.zats, {super.key});
  final BigInt zats;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Text.rich(
      TextSpan(
        text: formatZec(zats).replaceFirst(' ZEC', ''),
        children: [
          TextSpan(
            text: ' ZEC',
            style: TextStyle(
              fontSize: 18,
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
      semanticsLabel: formatZec(zats),
      style: theme.textTheme.displayMedium?.copyWith(
        fontSize: 40,
        height: 46 / 40,
      ),
    );
  }
}

/// A whole address, its first and last characters marked so they are easy to
/// compare with Vizor.
class ReviewAddress extends StatelessWidget {
  const ReviewAddress(
    this.address, {
    super.key,
    this.highlight = true,
    this.fontSize = 13,
    this.muted = false,
  });
  final String address;
  final bool highlight, muted;
  final double fontSize;

  static const _head = 9, _tail = 5;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final style = TextStyle(
      fontFamily: 'GeistMono',
      fontSize: fontSize,
      height: 1.55,
      color: muted ? colors.onSurfaceVariant : colors.onSurface,
    );
    if (!highlight || address.length <= _head + _tail) {
      return SelectableText(address, style: style);
    }
    final dark = Theme.of(context).brightness == Brightness.dark;
    final marked = TextStyle(
      backgroundColor: ZignerTheme.goldWell(context),
      color: dark ? const Color(0xFFF6CB5E) : SignerColors.ink,
      fontWeight: FontWeight.w500,
    );
    return SelectableText.rich(
      TextSpan(
        children: [
          TextSpan(text: address.substring(0, _head), style: marked),
          TextSpan(text: address.substring(_head, address.length - _tail)),
          TextSpan(
            text: address.substring(address.length - _tail),
            style: marked,
          ),
        ],
      ),
      style: style,
    );
  }
}

/// Shows memo text as plain, inert text: characters that are invisible or that
/// reorder text (bidi controls, zero-width and control characters) are shown
/// as their code, so a memo cannot disguise what it says. Line breaks and tabs
/// are kept.
@visibleForTesting
String visibleMemoText(String text) => text.replaceAllMapped(
  RegExp(
    r'[\u0000-\u0008\u000B-\u001F\u007F-\u009F\u061C\u200B-\u200F'
    r'\u2028-\u202E\u2060-\u2069\uFEFF]',
  ),
  (m) =>
      '⟨U+${m[0]!.codeUnitAt(0).toRadixString(16).toUpperCase().padLeft(4, '0')}⟩',
);

/// The memo an output carries to its recipient, as decrypted from the
/// transaction being signed.
class ReviewMemo extends StatelessWidget {
  const ReviewMemo(this.kind, this.memo, {super.key});
  final MemoKind kind;
  final String memo;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final binary = kind == MemoKind.binary;
    return DecoratedBox(
      decoration: BoxDecoration(
        // Drawn on an address well: the card colour sets it apart.
        color: colors.surface,
        borderRadius: BorderRadius.circular(4),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(
                  Icons.notes_rounded,
                  size: 14,
                  color: colors.onSurfaceVariant,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    binary
                        ? 'Memo · not text, ${memo.length ~/ 2} bytes'
                        : 'Memo',
                    style: theme.textTheme.bodySmall?.copyWith(fontSize: 12),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            SelectableText(
              binary ? memo : visibleMemoText(memo),
              style: binary
                  ? TextStyle(
                      fontFamily: 'GeistMono',
                      fontSize: 11,
                      height: 16 / 11,
                      color: colors.onSurfaceVariant,
                    )
                  : theme.textTheme.bodyMedium,
            ),
          ],
        ),
      ),
    );
  }
}

class _AddressWell extends StatelessWidget {
  const _AddressWell({
    required this.caption,
    required this.address,
    this.amount,
    this.memoKind = MemoKind.none,
    this.memo = '',
  });
  final String caption, address;
  final BigInt? amount;
  final MemoKind memoKind;
  final String memo;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(4),
      ),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    caption,
                    style: theme.textTheme.bodySmall?.copyWith(fontSize: 12),
                  ),
                ),
                if (amount case final amount?)
                  Text(
                    formatZec(amount),
                    style: TextStyle(
                      fontFamily: 'GeistMono',
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                      color: theme.colorScheme.onSurface,
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 6),
            ReviewAddress(address),
            if (memoKind != MemoKind.none) ...[
              const SizedBox(height: 10),
              ReviewMemo(memoKind, memo),
            ],
          ],
        ),
      ),
    );
  }
}

class _KeyValue extends StatelessWidget {
  const _KeyValue(
    this.label,
    this.value, {
    this.strong = false,
    this.mono = true,
  });
  final String label, value;
  final bool strong, mono;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final ink = theme.colorScheme.onSurface;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 14),
      child: Row(
        children: [
          Expanded(
            child: Text(
              label,
              style: strong
                  ? theme.textTheme.bodyLarge?.copyWith(
                      color: ink,
                      fontWeight: FontWeight.w500,
                    )
                  : theme.textTheme.bodyLarge?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
            ),
          ),
          const SizedBox(width: 12),
          Text(
            value,
            style: TextStyle(
              fontFamily: mono ? 'GeistMono' : 'Geist',
              fontSize: mono ? 14 : 15,
              fontWeight: strong || !mono ? FontWeight.w500 : FontWeight.w400,
              color: ink,
            ),
          ),
        ],
      ),
    );
  }
}

class _StackedValue extends StatelessWidget {
  const _StackedValue(this.label, this.value);
  final String label, value;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            label,
            style: theme.textTheme.bodyLarge?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 4),
          SelectableText(
            value,
            style: TextStyle(
              fontFamily: 'GeistMono',
              fontSize: 11,
              height: 16 / 11,
              color: theme.colorScheme.onSurface,
            ),
          ),
        ],
      ),
    );
  }
}

/// The shares as one bar, each part as wide as its amount, small parts kept
/// visible.
class _ShareBar extends StatelessWidget {
  const _ShareBar(this.shares);
  final List<ReviewShare> shares;

  static const _gap = 2.0, _minimum = 6.0;

  @override
  Widget build(BuildContext context) {
    final visible = shares.where((s) => s.zats > BigInt.zero).toList();
    final total = visible.fold(BigInt.zero, (sum, s) => sum + s.zats);
    if (total == BigInt.zero) return const SizedBox.shrink();
    return ExcludeSemantics(
      child: ClipRRect(
        borderRadius: BorderRadius.circular(5),
        child: SizedBox(
          height: 10,
          child: LayoutBuilder(
            builder: (context, constraints) {
              final room = constraints.maxWidth - _gap * (visible.length - 1);
              // Small parts keep a visible minimum; the rest share what is left.
              final small = [
                for (final s in visible) room * (s.zats / total) < _minimum,
              ];
              final smallCount = small.where((x) => x).length;
              final largeZats = [
                for (final (i, s) in visible.indexed)
                  if (!small[i]) s.zats,
              ].fold(BigInt.zero, (a, b) => a + b);
              final largeRoom = room - _minimum * smallCount;
              return Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final (i, s) in visible.indexed) ...[
                    if (i > 0) const SizedBox(width: _gap),
                    SizedBox(
                      width: small[i] || largeZats == BigInt.zero
                          ? _minimum
                          : largeRoom * (s.zats / largeZats),
                      child: ColoredBox(color: s.color),
                    ),
                  ],
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}

class _ShareRow extends StatelessWidget {
  const _ShareRow(this.share);
  final ReviewShare share;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final mono = TextStyle(
      fontFamily: 'GeistMono',
      fontSize: 11,
      height: 14 / 11,
      color: colors.onSurfaceVariant,
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 5),
            child: SizedBox.square(
              dimension: 12,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: share.color,
                  borderRadius: BorderRadius.circular(3),
                ),
              ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(share.title, style: theme.textTheme.titleMedium),
                          if (share.label case final label?)
                            Padding(
                              padding: const EdgeInsets.only(top: 2),
                              child: Text(label, style: mono),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 12),
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Text(
                          formatZec(share.zats).replaceFirst(' ZEC', ''),
                          semanticsLabel: formatZec(share.zats),
                          style: TextStyle(
                            fontFamily: 'GeistMono',
                            fontSize: 14,
                            fontWeight: FontWeight.w500,
                            color: share.positive
                                ? colors.tertiary
                                : colors.onSurface,
                          ),
                        ),
                        Text(formatZat(share.zats), style: mono),
                      ],
                    ),
                  ],
                ),
                if (share.caption case final caption?) ...[
                  const SizedBox(height: 4),
                  Text(caption, style: theme.textTheme.bodySmall),
                ],
                if (share.address case final address?) ...[
                  const SizedBox(height: 4),
                  ReviewAddress(
                    address,
                    highlight: share.highlightAddress,
                    fontSize: share.highlightAddress ? 12 : 11,
                    muted: !share.highlightAddress,
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}
