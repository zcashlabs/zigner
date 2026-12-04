import 'package:flutter/material.dart';

import '../security/seed_vault.dart';
import '../theme/signer_theme.dart';

/// The native vault validates each answer; Flutter cannot mark the backup complete.
class BackupQuiz extends StatefulWidget {
  const BackupQuiz({
    super.key,
    required this.questions,
    required this.onComplete,
    this.showCorrectAnswerFeedback = false,
  });
  final List<BackupQuestion> questions;
  final VoidCallback onComplete;
  final bool showCorrectAnswerFeedback;
  @override
  State<BackupQuiz> createState() => _BackupQuizState();
}

class _BackupQuizState extends State<BackupQuiz> {
  int _question = 0;
  bool _busy = false;
  String? _message, _wrongWord;
  int? _lastCorrectWord;
  Future<void> _answer(String word) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _message = null;
      _wrongWord = null;
    });
    try {
      final result = await const SeedVault().checkBackupWord(_question, word);
      if (!mounted) return;
      if (result.complete) {
        widget.onComplete();
      } else if (result.correct) {
        setState(() {
          _lastCorrectWord = widget.questions[_question].index + 1;
          _question++;
        });
      } else {
        setState(() {
          _wrongWord = word;
          _message =
              "That's not word #${widget.questions[_question].index + 1}. Look again — if your paper has a different word, fix it now.";
        });
      }
    } catch (e) {
      if (mounted) setState(() => _message = vaultErrorMessage(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final question = widget.questions[_question];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SignerCard(
          child: Column(
            children: [
              Text(
                'Question ${_question + 1} of ${widget.questions.length}',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: 12),
              Text(
                "What's written next to",
                style: Theme.of(context).textTheme.headlineSmall,
              ),
              Text(
                '#${question.index + 1}',
                style: Theme.of(context).textTheme.displayMedium,
              ),
              const SizedBox(height: 18),
              LayoutBuilder(
                builder: (context, constraints) => Wrap(
                  spacing: 12,
                  runSpacing: 12,
                  children: [
                    for (final word in question.choices)
                      SizedBox(
                        width: (constraints.maxWidth - 12) / 2,
                        child: OutlinedButton(
                          onPressed: _busy ? null : () => _answer(word),
                          style: word == _wrongWord
                              ? OutlinedButton.styleFrom(
                                  foregroundColor: Theme.of(context)
                                      .colorScheme
                                      .error,
                                  side: BorderSide(
                                    color: Theme.of(context).colorScheme.error,
                                  ),
                                )
                              : null,
                          child: Text(
                            word,
                            style: const TextStyle(
                              fontFamily: 'GeistMono',
                              fontSize: 14,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
        if (_message != null) ...[
          const SizedBox(height: 16),
          QuietNotice(_message!, tone: NoticeTone.danger),
        ] else if (widget.showCorrectAnswerFeedback &&
            _lastCorrectWord != null) ...[
          const SizedBox(height: 16),
          QuietNotice(
            'Word #$_lastCorrectWord was right.',
            tone: NoticeTone.success,
          ),
        ],
      ],
    );
  }
}
