import 'package:airgapped_zcash_signer/src/rust/api/vizor.dart';
import 'package:airgapped_zcash_signer/src/screens/review_screen.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  ReviewedOutput output(int transaction, int zats, String address) =>
      ReviewedOutput(
        transaction: transaction,
        ironwood: true,
        valueZat: BigInt.from(zats),
        address: address,
      );

  BatchReview review({
    int transactionCount = 1,
    required List<ReviewedOutput> outputs,
    int hidden = 0,
  }) => BatchReview(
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

  Future<void> show(WidgetTester tester, BatchReview review) async {
    tester.view.physicalSize = const Size(1080, 4000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: ReviewScreen(review: review, cbor: Uint8List(0)),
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
    expect(
      find.text('I checked each output, its address and the fee.'),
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
