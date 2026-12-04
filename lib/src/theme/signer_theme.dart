import 'package:flutter/material.dart';

class SignerAppearance extends InheritedWidget {
  const SignerAppearance({
    super.key,
    required this.mode,
    required this.onChanged,
    required super.child,
  });

  final ThemeMode mode;
  final Future<void> Function(ThemeMode) onChanged;

  static SignerAppearance? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<SignerAppearance>();

  @override
  bool updateShouldNotify(SignerAppearance oldWidget) => mode != oldWidget.mode;
}

abstract final class SignerColors {
  static const gold = Color(0xFFF4B728);
  static const ink = Color(0xFF1B1A1B);
  static const danger = Color(0xFFA3262C);

  // These accents are distinct from the paper and ink surfaces in both themes.
  static const mint = Color(0xFF1E6A44);
  static const destructive = danger;
}

abstract final class ZignerTheme {
  static ButtonStyle get goldButton => FilledButton.styleFrom(
    backgroundColor: SignerColors.gold,
    foregroundColor: SignerColors.ink,
  );

  static ButtonStyle dangerButton(BuildContext context) =>
      FilledButton.styleFrom(
        backgroundColor: Theme.of(context).brightness == Brightness.dark
            ? const Color(0xFFC9433F)
            : SignerColors.danger,
        foregroundColor: Colors.white,
      );

  static Color goldWell(BuildContext context) =>
      Theme.of(context).brightness == Brightness.dark
      ? const Color(0xFF3A2E10)
      : const Color(0xFFFBEFC8);

  static ThemeData build(Brightness brightness) {
    final dark = brightness == Brightness.dark;
    final paper = dark ? const Color(0xFF121112) : const Color(0xFFF6F5F1);
    final card = dark ? const Color(0xFF1C1B1C) : Colors.white;
    final well = dark ? const Color(0xFF252324) : const Color(0xFFEDEBE5);
    final line = dark ? const Color(0xFF343133) : const Color(0xFFDEDBD3);
    final ink = dark ? const Color(0xFFF3F1EC) : SignerColors.ink;
    final secondary = dark ? const Color(0xFFCFCBC3) : const Color(0xFF464445);
    final border = dark ? const Color(0xFF4A4648) : const Color(0xFFC9C5BB);
    final muted = dark ? const Color(0xFFA39E97) : const Color(0xFF686566);
    final error = dark ? const Color(0xFFF2807B) : SignerColors.danger;
    final scheme = ColorScheme.fromSeed(seedColor: ink, brightness: brightness)
        .copyWith(
          primary: ink,
          onPrimary: dark ? paper : Colors.white,
          surface: card,
          surfaceContainerHighest: well,
          onSurface: ink,
          onSurfaceVariant: muted,
          outline: line,
          outlineVariant: line,
          tertiary: dark ? const Color(0xFF6FCB98) : const Color(0xFF1E6A44),
          error: error,
        );
    final corners = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(4),
    );
    final base = ThemeData(colorScheme: scheme, fontFamily: 'Geist');
    return base.copyWith(
      scaffoldBackgroundColor: paper,
      appBarTheme: const AppBarTheme(backgroundColor: Colors.transparent),
      dividerColor: line,
      dividerTheme: DividerThemeData(color: line),
      listTileTheme: ListTileThemeData(textColor: ink, iconColor: ink),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          minimumSize: const Size(44, 44),
          shape: corners,
          textStyle: const TextStyle(
            fontFamily: 'Geist',
            fontSize: 15,
            decoration: TextDecoration.underline,
          ),
        ),
      ),
      chipTheme: base.chipTheme.copyWith(
        backgroundColor: well,
        selectedColor: well,
        labelStyle: TextStyle(color: ink, fontSize: 12),
        side: BorderSide(color: line),
      ),

      textTheme: base.textTheme.copyWith(
        displaySmall: TextStyle(
          fontFamily: 'Lora',
          fontSize: 32,
          height: 38 / 32,
          letterSpacing: -.48,
          fontWeight: FontWeight.w500,
          color: ink,
        ),
        displayMedium: TextStyle(fontFamily: 'Lora', fontSize: 44, color: ink),
        headlineSmall: TextStyle(
          fontFamily: 'Lora',
          fontSize: 22,
          height: 28 / 22,
          letterSpacing: -.22,
          fontWeight: FontWeight.w500,
          color: ink,
        ),
        titleMedium: TextStyle(
          fontFamily: 'Geist',
          fontSize: 15,
          height: 21 / 15,
          fontWeight: FontWeight.w500,
          color: ink,
        ),
        bodyLarge: TextStyle(
          fontFamily: 'Geist',
          fontSize: 15,
          height: 23 / 15,
          color: secondary,
        ),
        bodySmall: TextStyle(
          fontFamily: 'Geist',
          fontSize: 13,
          height: 19 / 13,
          color: muted,
        ),
        bodyMedium: TextStyle(
          fontFamily: 'Geist',
          fontSize: 14,
          height: 1.45,
          color: ink,
        ),
      ),
      inputDecorationTheme: InputDecorationThemeData(
        filled: true,
        fillColor: card,
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(4)),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(4),
          borderSide: BorderSide(color: border),
        ),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          minimumSize: const Size.fromHeight(54),
          disabledBackgroundColor: well,
          disabledForegroundColor: muted,
          textStyle: const TextStyle(
            fontFamily: 'Geist',
            fontSize: 16,
            fontWeight: FontWeight.w500,
          ),
          shape: corners,
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          minimumSize: const Size.fromHeight(54),
          disabledBackgroundColor: well,
          disabledForegroundColor: muted,
          textStyle: const TextStyle(
            fontFamily: 'Geist',
            fontSize: 16,
            fontWeight: FontWeight.w500,
          ),
          shape: corners,
          side: BorderSide(color: border),
          backgroundColor: Colors.transparent,
        ),
      ),
    );
  }
}

class SignerBackground extends StatelessWidget {
  const SignerBackground({super.key, required this.child});
  final Widget child;
  @override
  Widget build(BuildContext context) => ColoredBox(
    color: Theme.of(context).scaffoldBackgroundColor,
    child: child,
  );
}

class SignerCard extends StatelessWidget {
  const SignerCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(20),
  });
  final Widget child;
  final EdgeInsetsGeometry padding;
  @override
  Widget build(BuildContext context) => Material(
    color: Theme.of(context).colorScheme.surface,
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(8),
      side: BorderSide(color: Theme.of(context).colorScheme.outline),
    ),
    clipBehavior: Clip.antiAlias,
    child: SizedBox(
      width: double.infinity,
      child: Padding(padding: padding, child: child),
    ),
  );
}

/// A scrollable task with actions kept in reach, including with a large text size.
class SignerPage extends StatelessWidget {
  const SignerPage({
    super.key,
    this.title,
    this.description,
    this.header,
    required this.children,
    this.footer,
    this.onBack,
  });
  final String? title, description;
  final Widget? header, footer;
  final List<Widget> children;
  final VoidCallback? onBack;
  @override
  Widget build(BuildContext context) => Scaffold(
    body: SafeArea(
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                child: SizedBox(
                  height: 52,
                  child:
                      header ??
                      Row(
                        children: [
                          if (onBack != null) BackControl(onPressed: onBack!),
                          const Spacer(),
                          const TestnetBadge(),
                        ],
                      ),
                ),
              ),
              Expanded(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(24, 12, 24, 20),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (title != null)
                        Text(
                          title!,
                          style: Theme.of(context).textTheme.displaySmall,
                        ),
                      if (description != null) ...[
                        const SizedBox(height: 14),
                        Text(
                          description!,
                          style: Theme.of(context).textTheme.bodyLarge,
                        ),
                      ],
                      if (title != null || description != null)
                        const SizedBox(height: 20),
                      ...children,
                    ],
                  ),
                ),
              ),
              if (footer != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(24, 16, 24, 28),
                  child: footer!,
                ),
            ],
          ),
        ),
      ),
    ),
  );
}

class Eyebrow extends StatelessWidget {
  const Eyebrow(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) => Text(
    text.toUpperCase(),
    style: TextStyle(
      fontFamily: 'GeistMono',
      fontSize: 11,
      letterSpacing: 1.1,
      color: Theme.of(context).colorScheme.onSurfaceVariant,
    ),
  );
}

class BackControl extends StatelessWidget {
  const BackControl({
    super.key,
    required this.onPressed,
    this.icon = Icons.chevron_left_rounded,
    this.label = 'Go back',
  });

  final VoidCallback? onPressed;
  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) => IconButton.outlined(
    onPressed: onPressed,
    tooltip: label,
    style: IconButton.styleFrom(
      foregroundColor: Theme.of(context).colorScheme.onSurface,
      backgroundColor: Theme.of(context).colorScheme.surface,
      side: BorderSide(color: Theme.of(context).colorScheme.outline),
      minimumSize: const Size(44, 44),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
    ),
    icon: Icon(icon, size: 20),
  );
}

class SignerChip extends StatelessWidget {
  const SignerChip(this.label, {super.key, this.tone = NoticeTone.neutral});

  final String label;
  final NoticeTone tone;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final (fill, ink, border, dot) = switch (tone) {
      NoticeTone.neutral => (
        colors.surface,
        colors.onSurfaceVariant,
        colors.outline,
        colors.onSurfaceVariant,
      ),
      NoticeTone.caution => (
        ZignerTheme.goldWell(context),
        dark ? const Color(0xFFF6CB5E) : const Color(0xFF5E4100),
        dark ? const Color(0xFF5C4A17) : const Color(0xFFEED48A),
        SignerColors.gold,
      ),
      NoticeTone.danger => (
        colors.surface,
        colors.error,
        colors.outline,
        colors.error,
      ),
      NoticeTone.success => (
        dark ? const Color(0xFF16291F) : const Color(0xFFE2EFE6),
        colors.tertiary,
        dark ? const Color(0xFF26493A) : const Color(0xFFBFD9C8),
        colors.tertiary,
      ),
    };
    return Container(
      constraints: const BoxConstraints(minHeight: 28),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: fill,
        border: Border.all(color: border),
        borderRadius: BorderRadius.circular(99),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          DecoratedBox(
            decoration: BoxDecoration(color: dot, shape: BoxShape.circle),
            child: const SizedBox.square(dimension: 7),
          ),
          const SizedBox(width: 6),
          Text(
            label.toUpperCase(),
            style: TextStyle(
              color: ink,
              fontFamily: 'GeistMono',
              fontSize: 11,
              letterSpacing: .66,
            ),
          ),
        ],
      ),
    );
  }
}

class TestnetBadge extends StatelessWidget {
  const TestnetBadge({super.key});

  @override
  Widget build(BuildContext context) =>
      const SignerChip('Testnet', tone: NoticeTone.caution);
}

class ZignerBrand extends StatelessWidget {
  const ZignerBrand({super.key});
  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      const ZignerMark(),
      const SizedBox(width: 10),
      Flexible(
        child: Text(
          'Zigner',
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontFamily: 'Lora',
            fontSize: 20,
            fontWeight: FontWeight.w700,
            color: Theme.of(context).colorScheme.onSurface,
          ),
        ),
      ),
    ],
  );
}

class ZignerMark extends StatelessWidget {
  const ZignerMark({super.key});

  @override
  Widget build(BuildContext context) =>
      const CustomPaint(size: Size.square(32), painter: _ZPainter());
}

class _ZPainter extends CustomPainter {
  const _ZPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = SignerColors.ink;
    canvas.drawRRect(RRect.fromRectXY(Offset.zero & size, 7, 7), paint);
    paint.color = SignerColors.gold;
    canvas.drawRect(const Rect.fromLTWH(7, 7, 18, 3), paint);
    canvas.drawRect(const Rect.fromLTWH(7, 22, 18, 3), paint);
    for (var i = 0; i < 4; i++) {
      canvas.drawRect(Rect.fromLTWH(19 - i * 3.0, 10 + i * 3.0, 3, 3), paint);
    }
    paint.color = SignerColors.gold.withValues(alpha: .45);
    canvas.drawRect(const Rect.fromLTWH(22, 13, 3, 3), paint);
    canvas.drawRect(const Rect.fromLTWH(7, 16, 3, 3), paint);
    paint.color = const Color(0xFFF6F5F1);
    canvas.drawRect(const Rect.fromLTWH(25, 25, 2, 2), paint);
  }

  @override
  bool shouldRepaint(_ZPainter oldDelegate) => false;
}

class SetupProgress extends StatelessWidget {
  const SetupProgress({super.key, required this.step, required this.onBack});
  final int step;
  final VoidCallback onBack;
  @override
  Widget build(BuildContext context) => Row(
    children: [
      BackControl(onPressed: onBack),
      const SizedBox(width: 20),
      Expanded(
        child: Row(
          children: [
            for (var i = 1; i <= 4; i++)
              Expanded(
                child: Container(
                  margin: const EdgeInsets.symmetric(horizontal: 3),
                  height: 4,
                  decoration: BoxDecoration(
                    color: i <= step
                        ? Theme.of(context).colorScheme.onSurface
                        : Theme.of(context).colorScheme.outline,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
          ],
        ),
      ),
      const SizedBox(width: 16),
      Text('$step of 4', style: const TextStyle(fontSize: 12)),
    ],
  );
}

class InfoRow extends StatelessWidget {
  const InfoRow({
    super.key,
    required this.icon,
    required this.title,
    required this.detail,
    this.color,
  });
  final IconData icon;
  final String title, detail;
  final Color? color;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 14),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: 36,
          height: 36,
          decoration: BoxDecoration(
            color: Theme.of(context).colorScheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(4),
          ),
          child: Icon(
            icon,
            size: 20,
            color: color ?? Theme.of(context).colorScheme.onSurface,
          ),
        ),
        const SizedBox(width: 14),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title, style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: 2),
              Text(detail, style: Theme.of(context).textTheme.bodySmall),
            ],
          ),
        ),
      ],
    ),
  );
}

enum NoticeTone { neutral, caution, danger, success }

class QuietNotice extends StatelessWidget {
  const QuietNotice(
    this.text, {
    super.key,
    this.warning = false,
    this.tone = NoticeTone.neutral,
  });

  final String text;
  final bool warning;
  final NoticeTone tone;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final brightness = Theme.of(context).brightness;
    final (surface, foreground, icon) = switch (warning
        ? NoticeTone.caution
        : tone) {
      NoticeTone.neutral => (
        colors.surfaceContainerHighest,
        colors.onSurface,
        Icons.info_outline,
      ),
      NoticeTone.caution =>
        brightness == Brightness.dark
            ? (
                const Color(0xFF3A2E10),
                const Color(0xFFF6CB5E),
                Icons.info_outline,
              )
            : (
                const Color(0xFFFBEFC8),
                const Color(0xFF5E4100),
                Icons.info_outline,
              ),
      NoticeTone.danger =>
        brightness == Brightness.dark
            ? (
                const Color(0xFF3B1817),
                const Color(0xFFF2807B),
                Icons.warning_amber_rounded,
              )
            : (
                const Color(0xFFF7E2E0),
                SignerColors.danger,
                Icons.warning_amber_rounded,
              ),
      NoticeTone.success =>
        brightness == Brightness.dark
            ? (
                const Color(0xFF16291F),
                const Color(0xFF6FCB98),
                Icons.check_circle_outline,
              )
            : (
                const Color(0xFFE2EFE6),
                const Color(0xFF1E6A44),
                Icons.check_circle_outline,
              ),
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: surface,
        borderRadius: BorderRadius.circular(4),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, color: foreground, size: 18),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              text,
              style: TextStyle(color: foreground, fontSize: 13, height: 1.5),
            ),
          ),
        ],
      ),
    );
  }
}
