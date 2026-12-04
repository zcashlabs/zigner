import 'package:flutter/material.dart';

import '../security/seed_vault.dart';
import '../theme/signer_theme.dart';
import '../util/zec_format.dart';
import '../widgets/animated_ur_qr.dart';
import '../widgets/vault_illustration.dart';

class SignatureScreen extends StatelessWidget {
  const SignatureScreen({
    super.key,
    required this.signature,
    this.approvedTotal,
  });

  final SignedBatchResult signature;
  final BigInt? approvedTotal;

  @override
  Widget build(BuildContext context) => SignerPage(
    header: const Row(
      children: [
        Expanded(child: ZignerBrand()),
        SizedBox(width: 12),
        SignerChip('Signed', tone: NoticeTone.success),
      ],
    ),
    footer: FilledButton(
      onPressed: () => Navigator.of(context).popUntil((route) => route.isFirst),
      child: const Text('Vizor has it — done'),
    ),
    children: [
      Row(
        children: [
          const VaultIllustration(
            VaultIllustrationKind.seal,
            width: 65,
            height: 56,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Eyebrow(
                  approvedTotal == null
                      ? '${signature.signatureCount} signatures ready'
                      : '${formatZec(approvedTotal!)} in approved outputs',
                ),
                Text(
                  'Now show this to Vizor.',
                  style: Theme.of(context).textTheme.displaySmall
                      ?.copyWith(fontSize: 26, height: 32 / 26),
                ),
              ],
            ),
          ),
        ],
      ),
      const SizedBox(height: 16),
      Text(
        'Vizor scans this code to receive your signature, then sends the payment.',
        style: Theme.of(context).textTheme.bodyLarge,
      ),
      const SizedBox(height: 16),
      Center(
        child: AnimatedUrQr(
          parts: signature.urParts,
          caption: 'Moving code · keep this screen open until Vizor confirms',
        ),
      ),
    ],
  );
}
