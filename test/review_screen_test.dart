import 'package:airgapped_zcash_signer/src/rust/api/vizor.dart';
import 'package:airgapped_zcash_signer/src/screens/review_screen.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  ReviewedOutput output(
    int transaction,
    int zats,
    String address, [
    OutputKind kind = OutputKind.unlabelled,
  ]) => ReviewedOutput(
    transaction: transaction,
    ironwood: true,
    valueZat: BigInt.from(zats),
    address: address,
    kind: kind,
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

  testWidgets('shows the fee, each output and no fee placeholder', (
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
    expect(find.text('0.0099 ZEC'), findsOneWidget);
    expect(find.text('Network fee'), findsOneWidget);
    expect(find.text('0.0001 ZEC'), findsOneWidget);
    expect(find.text('Output 1 · Ironwood'), findsOneWidget);
    expect(find.text('0.0025 ZEC'), findsOneWidget);
    expect(find.text('utest1payee'), findsOneWidget);
    expect(find.text('Output 2 · Ironwood'), findsOneWidget);
    expect(find.textContaining('Not supplied'), findsNothing);
    expect(find.textContaining('zero-value'), findsNothing);
    expect(find.text('ALL OUTPUTS · NOT LABELLED'), findsOneWidget);
    expect(find.text(detectionOffNotice), findsOneWidget);
    expect(find.text('Turn it on'), findsOneWidget);
    expect(
      find.text(
        'I checked each output and understand that change is not labelled.',
      ),
      findsOneWidget,
    );
  });

  testWidgets('labelled: the amount sent leads, change is set apart', (
    tester,
  ) async {
    await show(
      tester,
      review(
        labelled: true,
        outputs: [
          output(1, 250000, 'utest1payee', OutputKind.sentToOthers),
          output(1, 740000, 'utest1change', OutputKind.change),
        ],
      ),
    );
    expect(find.text('YOU SEND'), findsOneWidget);
    expect(find.text('0.0025 ZEC'), findsNWidgets(2));
    expect(find.text('Change back to you'), findsOneWidget);
    expect(find.text('0.0074 ZEC'), findsNWidgets(2));
    expect(find.text('To your own addresses'), findsNothing);
    expect(find.text('Sent to others'), findsOneWidget);
    expect(find.text('Change'), findsOneWidget);
    expect(find.text('Returns to this account’s change key.'), findsOneWidget);
    expect(find.text(otherWalletNote), findsOneWidget);
    expect(find.text(detectionOffNotice), findsNothing);
    expect(
      find.text('I checked the amount sent, each recipient and the fee.'),
      findsOneWidget,
    );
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
    expect(find.text('NOTHING LEAVES YOUR ACCOUNT'), findsOneWidget);
    expect(find.text('0 ZEC'), findsOneWidget);
    expect(find.text('To your own addresses'), findsNWidgets(2));
    expect(
      find.text('These addresses belong to this signer’s account.'),
      findsOneWidget,
    );
    expect(find.text('Sent to others'), findsNothing);
    expect(
      find.text(
        'This request only moves funds between your own addresses and pays the fee.',
      ),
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
    expect(find.text('NOTHING LEAVES YOUR ACCOUNT'), findsNothing);
    expect(find.text('YOU SEND NOTHING · YOU PAY A HIGH FEE'), findsOneWidget);
    // The headline is the fee, and the fee line repeats it.
    expect(find.text('0.0001 ZEC'), findsNWidgets(2));
  });

  testWidgets('unlabelled with stored keys asks to lock and unlock', (
    tester,
  ) async {
    await show(tester, review(outputs: [output(1, 1, 'a')]), stored: true);
    expect(find.text(sessionWipedNotice), findsOneWidget);
    expect(find.text('Turn it on'), findsNothing);
  });

  testWidgets('labelled batch keeps transaction prefixes in each section', (
    tester,
  ) async {
    await show(
      tester,
      review(
        labelled: true,
        transactionCount: 2,
        outputs: [
          output(1, 1000, 'a', OutputKind.sentToOthers),
          output(2, 2000, 'b', OutputKind.change),
        ],
        hidden: 1,
      ),
    );
    expect(find.text('Transaction 1 · Output 1 · Ironwood'), findsOneWidget);
    expect(find.text('Transaction 2 · Output 1 · Ironwood'), findsOneWidget);
    expect(
      find.text('1 zero-value output is hidden. It moves no funds.'),
      findsOneWidget,
    );
  });

  testWidgets('a batch names the transaction and counts hidden outputs', (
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
    expect(
      find.text('3 zero-value outputs are hidden. They move no funds.'),
      findsOneWidget,
    );
    expect(find.text('0.0002 ZEC'), findsOneWidget);
  });

  test('labels and notices', () {
    final orchard = ReviewedOutput(
      transaction: 1,
      ironwood: false,
      valueZat: BigInt.one,
      address: 'x',
      kind: OutputKind.unlabelled,
    );
    expect(outputLabels([orchard], 1), ['Output 1 · Orchard']);
    expect(outputLabels([orchard, orchard, output(2, 1, 'y')], 2), [
      'Transaction 1 · Output 1 · Orchard',
      'Transaction 1 · Output 2 · Orchard',
      'Transaction 2 · Output 1 · Ironwood',
    ]);
    expect(feeLabel(1), 'Network fee');
    expect(
      hiddenOutputsNotice(1),
      '1 zero-value output is hidden. It moves no funds.',
    );
  });
}
