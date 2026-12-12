import 'package:airgapped_zcash_signer/src/app.dart';
import 'package:airgapped_zcash_signer/src/rust/frb_generated.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

Future<void> main() => runZigner(RustLib.init);

/// Starts Zigner, or a fixed error screen if the Rust library cannot load.
@visibleForTesting
Future<void> runZigner(Future<void> Function() initRust) async {
  WidgetsFlutterBinding.ensureInitialized();
  LicenseRegistry.addLicense(() async* {
    for (final name in ['manrope', 'inter', 'jetbrainsmono']) {
      yield LicenseEntryWithLineBreaks([
        name,
      ], await rootBundle.loadString('assets/fonts/$name-OFL.txt'));
    }
  });
  try {
    await initRust();
  } catch (_) {
    runApp(const StartupFailureApp());
    return;
  }
  runApp(const SignerApp());
}

/// Shown when the signing component cannot start. It performs no vault or
/// channel operation.
class StartupFailureApp extends StatelessWidget {
  const StartupFailureApp({super.key});

  static const message = 'Zigner’s signing component could not start. Reinstall the app.';

  @override
  Widget build(BuildContext context) => const MaterialApp(
    debugShowCheckedModeBanner: false,
    home: Scaffold(
      body: SafeArea(
        child: Padding(
          padding: EdgeInsets.all(32),
          child: Center(child: Text(message, textAlign: TextAlign.center)),
        ),
      ),
    ),
  );
}
