import 'package:material_ui/material_ui.dart';

import 'seed_vault.dart';

class VaultRoute<T> extends MaterialPageRoute<T> {
  VaultRoute({required super.builder}) : super(allowSnapshotting: false);

  final _epoch = SeedVault.sessionEpoch.value;

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) => ValueListenableBuilder<int>(
    valueListenable: SeedVault.sessionEpoch,
    builder: (context, epoch, child) => epoch == _epoch ? child! : const SizedBox.expand(),
    child: super.buildPage(context, animation, secondaryAnimation),
  );
}
