import 'package:flutter/material.dart';

import '../theme/signer_theme.dart';

class WordGrid extends StatelessWidget {
  const WordGrid({super.key, required this.words});

  final List<String> words;

  @override
  Widget build(BuildContext context) => SignerCard(
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
    child: LayoutBuilder(
      builder: (context, constraints) {
        final twoColumns = MediaQuery.textScalerOf(context).scale(15) <= 22;
        final width = twoColumns
            ? (constraints.maxWidth - 20) / 2
            : constraints.maxWidth;
        return Wrap(
          spacing: 20,
          children: [
            for (final (index, word) in words.indexed)
              SizedBox(
                width: width,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    border: Border(
                      bottom: BorderSide(
                        color: Theme.of(context).colorScheme.outline,
                      ),
                    ),
                  ),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: 34),
                    child: Row(
                      children: [
                        Text(
                          '${index + 1}'.padLeft(2, '0'),
                          style: TextStyle(
                            fontFamily: 'GeistMono',
                            fontSize: 11,
                            color: Theme.of(context)
                                .colorScheme
                                .onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            word,
                            style: const TextStyle(
                              fontFamily: 'GeistMono',
                              fontSize: 15,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    ),
  );
}
