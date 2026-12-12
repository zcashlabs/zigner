final _zatoshisPerZec = BigInt.from(100000000);
final _trailingZeros = RegExp(r'0+$');

String formatZec(BigInt zatoshis) {
  final sign = zatoshis.isNegative ? '-' : '';
  final magnitude = zatoshis.abs();
  final whole = magnitude ~/ _zatoshisPerZec;
  final fraction = (magnitude % _zatoshisPerZec)
      .toString()
      .padLeft(8, '0')
      .replaceFirst(_trailingZeros, '');
  return fraction.isEmpty ? '$sign$whole ZEC' : '$sign$whole.$fraction ZEC';
}
