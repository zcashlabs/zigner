import 'package:airgapped_zcash_signer/src/rust/api/vizor.dart';
import 'package:airgapped_zcash_signer/src/screens/review_screen.dart';
import 'package:airgapped_zcash_signer/src/util/zec_format.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  ReviewedOutput output(
    int transaction,
    int zats,
    String address, [
    OutputKind kind = OutputKind.unlabelled,
    MemoKind memoKind = MemoKind.none,
    String memo = '',
  ]) => ReviewedOutput(
    transaction: transaction,
    ironwood: true,
    valueZat: BigInt.from(zats),
    address: address,
    kind: kind,
    memoKind: memoKind,
    memo: memo,
  );

  BigInt total(List<ReviewedOutput> outputs, OutputKind kind) => outputs
      .where((o) => o.kind == kind)
      .fold(BigInt.zero, (sum, o) => sum + o.valueZat);

  BatchReview review({
    int transactionCount = 1,
    required List<ReviewedOutput> outputs,
    int hidden = 0,
    bool labelled = false,
    bool highFee = false,
  }) => BatchReview(
    highFee: highFee,
    labelled: labelled,
    sentTotalZat: total(outputs, OutputKind.sentToOthers),
    ownAddressTotalZat: total(outputs, OutputKind.ownAddress),
    changeTotalZat: total(outputs, OutputKind.change),
    reviewDigest: 'review',
    requestIdHex: 'abab',
    transactionCount: transactionCount,
    orchardSpendCount: 0,
    ironwoodSpendCount: transactionCount,
    visibleOutputTotalZat: outputs.fold(
      BigInt.zero,
      (sum, output) => sum + output.valueZat,
    ),
    feeZat: BigInt.from(10000 * transactionCount),
    outputs: outputs,
    hiddenZeroValueOutputs: hidden,
    requestDigest: 'digest',
    warnings: const [],
  );

  Future<void> show(
    WidgetTester tester,
    BatchReview review, {
    bool stored = false,
  }) async {
    tester.view.physicalSize = const Size(1080, 4000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: ReviewScreen(
          review: review,
          cbor: Uint8List(0),
          changeDetectionStored: stored,
          onTurnOn: () {},
        ),
      ),
    );
  }

  String headline(WidgetTester tester) =>
      formatZec(tester.widget<ZecAmount>(find.byType(ZecAmount)).zats);

  Finder rich(String text) => find.text(text, findRichText: true);

  Future<void> openDetails(WidgetTester tester) async {
    await tester.tap(find.text('Full details'));
    await tester.pumpAndSettle();
  }

  testWidgets('unlabelled: every output, the fee and the repair offer', (
    tester,
  ) async {
    await show(
      tester,
      review(
        outputs: [
          output(1, 250000, 'utest1payee'),
          output(1, 740000, 'utest1change'),
        ],
      ),
    );
    expect(find.text('All outputs, change included'), findsOneWidget);
    expect(headline(tester), '0.0099 ZEC');
    expect(find.text('Network fee'), findsOneWidget);
    expect(find.text('0.0001 ZEC'), findsOneWidget);
    expect(find.text('Total cost'), findsNothing);
    expect(find.text('Output 1 · Ironwood'), findsOneWidget);
    expect(find.text('0.0025 ZEC'), findsOneWidget);
    expect(rich('utest1payee'), findsOneWidget);
    expect(find.text('Output 2 · Ironwood'), findsOneWidget);
    expect(find.textContaining('zero-value'), findsNothing);
    expect(find.text(detectionOffNotice), findsOneWidget);
    expect(find.text('Turn it on'), findsOneWidget);
    expect(
      find.text(
        'I checked each output and understand that change is not labelled.',
      ),
      findsOneWidget,
    );
    await openDetails(tester);
    expect(find.text('Output 1 · Ironwood'), findsOneWidget);
    expect(find.text('250,000 zat'), findsOneWidget);
  });

  testWidgets('labelled: the amount sent leads, change is in the details', (
    tester,
  ) async {
    await show(
      tester,
      review(
        labelled: true,
        outputs: [
          output(
            1,
            250000,
            'utest1m6h0x5p0ryej3e4raszk4yrjx',
            OutputKind.sentToOthers,
          ),
          output(1, 740000, 'utest1change', OutputKind.change),
        ],
      ),
    );
    expect(find.text('You’re sending'), findsOneWidget);
    expect(headline(tester), '0.0025 ZEC');
    expect(find.text('To this address'), findsOneWidget);
    expect(rich('utest1m6h0x5p0ryej3e4raszk4yrjx'), findsOneWidget);
    expect(find.text('0.0001 ZEC'), findsOneWidget);
    expect(find.text('Total cost'), findsOneWidget);
    expect(find.text('0.0026 ZEC'), findsOneWidget);
    expect(rich('utest1change'), findsNothing);
    expect(find.text(detectionOffNotice), findsNothing);
    expect(
      find.text('The address and amount match what I entered in Vizor.'),
      findsOneWidget,
    );
    final approve = find.widgetWithText(FilledButton, 'Approve and sign');
    expect(tester.widget<FilledButton>(approve).onPressed, isNull);
    await tester.tap(find.byType(Checkbox));
    await tester.pump();
    expect(tester.widget<FilledButton>(approve).onPressed, isNotNull);

    await openDetails(tester);
    expect(find.text('Where your ZEC goes'), findsOneWidget);
    expect(
      rich('Uses 0.01 ZEC from your wallet, split three ways.'),
      findsOneWidget,
    );
    expect(find.text('To the receiver'), findsOneWidget);
    expect(find.text('Comes back to you'), findsOneWidget);
    expect(find.text('740,000 zat'), findsOneWidget);
    expect(rich('utest1change'), findsOneWidget);
    expect(find.text(otherWalletNote), findsOneWidget);
    expect(find.text('0 Orchard · 1 Ironwood'), findsOneWidget);
  });

  testWidgets('labelled: nothing leaves the account', (tester) async {
    await show(
      tester,
      review(
        labelled: true,
        outputs: [
          output(1, 500000, 'utest1own', OutputKind.ownAddress),
          output(1, 490000, 'utest1change', OutputKind.change),
        ],
      ),
    );
    expect(find.text('Nothing leaves your account'), findsOneWidget);
    expect(headline(tester), '0 ZEC');
    expect(find.text('To this address'), findsNothing);
    expect(
      find.text(
        'This request only moves funds between your own addresses and pays the fee.',
      ),
      findsOneWidget,
    );
    expect(
      find.text('I checked where the funds go and the fee.'),
      findsOneWidget,
    );
    await openDetails(tester);
    expect(find.text('To your own address'), findsOneWidget);
    expect(
      find.text('This address belongs to this signer’s account.'),
      findsOneWidget,
    );
  });

  testWidgets('a high fee is never shown as nothing leaving', (tester) async {
    await show(
      tester,
      review(
        labelled: true,
        highFee: true,
        outputs: [output(1, 1000, 'utest1change', OutputKind.change)],
      ),
    );
    expect(find.text('Nothing leaves your account'), findsNothing);
    expect(find.text('You send nothing, but pay a high fee'), findsOneWidget);
    // The headline is the fee, and the fee line repeats it.
    expect(headline(tester), '0.0001 ZEC');
    expect(find.text('0.0001 ZEC'), findsWidgets);
  });

  testWidgets('unlabelled with stored keys asks to lock and unlock', (
    tester,
  ) async {
    await show(tester, review(outputs: [output(1, 1, 'a')]), stored: true);
    expect(find.text(sessionWipedNotice), findsOneWidget);
    expect(find.text('Turn it on'), findsNothing);
  });

  testWidgets('labelled batch names the transaction of each output', (
    tester,
  ) async {
    await show(
      tester,
      review(
        labelled: true,
        transactionCount: 2,
        outputs: [
          output(1, 1000, 'a', OutputKind.sentToOthers),
          output(2, 2000, 'b', OutputKind.sentToOthers),
          output(2, 3000, 'c', OutputKind.change),
        ],
        hidden: 1,
      ),
    );
    expect(find.text('Transaction 1 · to this address'), findsOneWidget);
    expect(find.text('Transaction 2 · to this address'), findsOneWidget);
    expect(find.text('Network fee (all transactions)'), findsOneWidget);
    expect(
      find.text('The addresses and amounts match what I entered in Vizor.'),
      findsOneWidget,
    );
    await openDetails(tester);
    expect(find.text('To receiver 1'), findsOneWidget);
    expect(find.text('To receiver 2'), findsOneWidget);
    expect(find.text('Transaction 1 · Output 1 · Ironwood'), findsOneWidget);
    expect(find.text('Transaction 2 · Output 1 · Ironwood'), findsOneWidget);
    expect(find.text('Transaction 2 · Output 2 · Ironwood'), findsOneWidget);
    expect(find.textContaining('zero-value'), findsNothing);
  });

  testWidgets('a batch hides zero-value outputs and the fee is for all', (
    tester,
  ) async {
    await show(
      tester,
      review(
        transactionCount: 2,
        outputs: [output(1, 1000, 'a'), output(2, 2000, 'b')],
        hidden: 3,
      ),
    );
    expect(find.text('Transaction 1 · Output 1 · Ironwood'), findsOneWidget);
    expect(find.text('Transaction 2 · Output 1 · Ironwood'), findsOneWidget);
    expect(find.text('Network fee (all transactions)'), findsOneWidget);
    expect(find.text('0.0002 ZEC'), findsOneWidget);
    await openDetails(tester);
    expect(find.textContaining('zero-value'), findsNothing);
  });

  testWidgets('a memo shows on the signing screen, not in the details', (
    tester,
  ) async {
    await show(
      tester,
      review(
        labelled: true,
        outputs: [
          output(
            1,
            250000,
            'utest1payee',
            OutputKind.sentToOthers,
            MemoKind.text,
            'Invoice 42',
          ),
          output(1, 740000, 'utest1change', OutputKind.change),
        ],
      ),
    );
    expect(find.text('Memo'), findsOneWidget);
    expect(find.text('Invoice 42'), findsOneWidget);
    expect(find.text('Change back to you'), findsNothing);
    await openDetails(tester);
    expect(find.byType(ReviewMemo), findsNothing);
  });

  testWidgets('a memo on an output that stays in the account is shown too', (
    tester,
  ) async {
    await show(
      tester,
      review(
        labelled: true,
        outputs: [
          output(
            1,
            500000,
            'utest1own',
            OutputKind.ownAddress,
            MemoKind.text,
            'Note to self',
          ),
          output(
            1,
            490000,
            'utest1change',
            OutputKind.change,
            MemoKind.text,
            'Change memo',
          ),
        ],
      ),
    );
    expect(find.text('To your own address'), findsOneWidget);
    expect(find.text('Note to self'), findsOneWidget);
    expect(find.text('Change back to you'), findsOneWidget);
    expect(find.text('Change memo'), findsOneWidget);
    expect(find.text('0.005 ZEC'), findsOneWidget);
  });

  testWidgets('no memo, no memo section', (tester) async {
    await show(
      tester,
      review(
        labelled: true,
        outputs: [output(1, 250000, 'utest1payee', OutputKind.sentToOthers)],
      ),
    );
    expect(find.byType(ReviewMemo), findsNothing);
  });

  testWidgets('a binary memo shows its size and hex', (tester) async {
    await show(
      tester,
      review(
        outputs: [
          output(
            1,
            250000,
            'utest1payee',
            OutputKind.unlabelled,
            MemoKind.binary,
            'ff010203',
          ),
        ],
      ),
    );
    expect(find.text('Memo · not text, 4 bytes'), findsOneWidget);
    expect(find.text('ff010203'), findsOneWidget);
  });

  test('memo text cannot hide or reorder what it says', () {
    expect(visibleMemoText('Pay\nme\tnow'), 'Pay\nme\tnow');
    expect(visibleMemoText('abc\u202Edcba'), 'abc⟨U+202E⟩dcba');
    expect(visibleMemoText('a\u200Bb\u0000c'), 'a⟨U+200B⟩b⟨U+0000⟩c');
    expect(visibleMemoText('Zcash ⚡ ok'), 'Zcash ⚡ ok');
  });

  test('labels and notices', () {
    final orchard = ReviewedOutput(
      transaction: 1,
      ironwood: false,
      valueZat: BigInt.one,
      address: 'x',
      kind: OutputKind.unlabelled,
      memoKind: MemoKind.none,
      memo: '',
    );
    expect(outputLabels([orchard], 1), ['Output 1 · Orchard']);
    expect(outputLabels([orchard, orchard, output(2, 1, 'y')], 2), [
      'Transaction 1 · Output 1 · Orchard',
      'Transaction 1 · Output 2 · Orchard',
      'Transaction 2 · Output 1 · Ironwood',
    ]);
    expect(feeLabel(1), 'Network fee');
    expect(formatZat(BigInt.from(250000)), '250,000 zat');
    expect(formatZat(BigInt.from(999)), '999 zat');
    expect(formatZat(BigInt.from(1000000)), '1,000,000 zat');
  });
}
