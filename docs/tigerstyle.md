# Zigner TigerStyle migration plan

Apply [TigerStyle](https://tigerstyle.dev/) in order of safety, performance and developer experience.
Preserve the documented prototype, visual design, testnet protocol, stored bytes and public APIs.

1. Inventory every tracked area. Record coverage, concrete fixes and justified exceptions here.
   Regenerate bindings only for changed interfaces. Verify generated, vendored and binary inputs
   through their consumers. Leave their upstream formatting intact.
2. Trace each flow below through Dart, platform channels, Kotlin, JNI and Rust where applicable.
   Bound work, memory, queues, inputs and retries before expensive operations. Use checked units,
   paired producer and consumer checks, explicit errors and release-active invariants. Reject
   invalid external data safely. Keep secret ownership, zeroization and worker lifetimes explicit.
3. Simplify control flow throughout hand-written code including UI, tests and tooling. Prefer
   exhaustive states, local immutable data, descriptive unit-bearing names, shallow branches,
   functions within 70 lines and lines within 100 columns. Document necessary exceptions.
   Minimize copies and per-frame allocations. Keep framework lifetimes and idiomatic formatters.
4. Audit Android variants, manifests, Gradle, rust_builder, bridge configuration, dependencies,
   shell scripts and release checks. Preserve offline builds' runtime restrictions and isolate
   debug hooks. Update instructions, fixtures and regression tests alongside changes.

## Flow contract and test matrix

Use README behavior and existing vectors as the compatibility oracle. Verify each row through
its entry points and add focused boundary and failure tests where coverage is missing.

| ID | Sequence | Expected outcome and evidence |
| --- | --- | --- |
| F1 | Create, quiz, authenticate, save, restart or import with passphrase | Only valid material persists. Verify backup status, failed quiz, cancellation and retry. |
| F2 | Unlock, background, resume, overlap operations, repair lost view key | Relock, reject stale callbacks, allow fresh retry and verify repair without replacing signer. |
| F3 | Authenticate export, animate account, scan fragmented request | Match account and request vectors. Test denied camera, duplicate, malformed and oversized frames, reset and rescan. |
| F4 | Review outputs, approve, authenticate, sign, return QR | Verify totals, change, fees and both supported pools. Reject unsupported networks, pools, overflow, cancellation and stale requests without signatures. |
| F5 | Practice backup, cancel erase, confirm erase, restart | Preserve on cancellation. Verify authenticated cleanup of both keys and files only in isolated test app. Check partial failures and recovery. |
| F6 | Build debug, self-test and release variants | Verify hook isolation, bad registration failure and release manifest with project tools. |

## Acceptance

Run format checks, Flutter analysis and tests, Rust tests and lint, Android JVM tests, builds
and release verification. Run integration suites and composed fixture round trip on the physical
GrapheneOS Pixel with isolated test data. Record actual outcomes, limitations and test counts.
Never use real funds or alter an existing signer. Retest changes after fixes. Open a draft against
origin/main after testing. Review the entire diff independently and resolve and recheck any
P0 or P1 before merging the reviewed revision.

## refactor(signer): apply explicit limits and resource ownership

| Repository area | Coverage and changes |
| --- | --- |
| Root configuration and documentation | Reviewed `.gitignore`, Flutter-managed `.metadata`, analyzer settings, package manifests and lockfiles, and the bridge configuration. Aligned Android build pins with the installed Flutter SDK. Migrated to Flutter's Material package while retaining the app theme, bundled font families, and interface text. README describes release and isolated device validation. |
| Flutter app, routes, theme and widgets | Audited startup, privacy shield, setup, backup quiz, home, review, signing, settings, export and scan screens. Split setup and review composition, reset approval for new review digests, cap pending vault calls, reject overlapping authentication, guard camera callbacks by view identity, and suspend QR animation offstage. Bound the QR cache to eight frames. |
| Android application and services | Reviewed every main Kotlin source plus debug, profile, release, and vault-test source sets. One native operation owns its prompt and worker reservation. Auth deadlines and credential return are explicit. Stale operations cannot dispatch or publish results, and background cleanup coalesces. Setup drafts record whether they are generated, imported, or practice material. Backup indices and decrypted buffers are cleared where owned. |
| Encrypted files and local metadata | Preserve the seed and view-key envelope headers, AAD, aliases, and payload bytes. Bound actual AtomicFile reads, including legacy backup-file recovery. An authenticated erase records an intent before destruction, checks both keys and both files, and retries idempotently after a partial failure. Empty-vault protection checks use a disposable probe key. |
| Camera and UR scan | CameraX keeps the latest analysis frame and Flutter receives at most one unacknowledged code. Validate luma geometry and truncation before allocation, cap luma storage at 4 MiB, and throttle analyses to a 66 ms minimum interval. Rust admits 4,296-character multipart frames with matching URI and CBOR metadata, at most 1,024 original fragments and 256 distinct mixed inputs, and an 80 KiB reconstructed request. Verify the reconstructed checksum. The scanner supports explicit reset and accepts repeated or reordered parts. |
| Rust review, signing, vault and runtime | Reviewed the bridge API, demo API, BIP-39, allocator, JNI, runtime initialization, secret thread, view-key session, and self-test code. Bound PCZB transaction count before deserialization, check testnet metadata and supported pools, cap shielded actions and output-address size, verify amounts and commitments before using the seed, and check actual signature counts and UR response lengths. Reuse parsed batches, classify each output once during review, and drop stale view-key loads after a session clear. |
| Bridge, upstream dependencies and binaries | The public Flutter and JNI interfaces retain their signatures. The checked-in FRB consumer tests verify the interface allowlist. Cargo uses the existing locked CRC, CBOR and Postcard dependencies directly. Cargokit remains upstream-formatted and is exercised by the Android builds. The Android library wrapper uses the app's AGP version. Flutter-managed wrappers and non-Android plugin scaffolds follow their upstream lifecycle. |
| Manifests, Android resources and Flutter assets | Audited backup, overlay, camera, biometric and network declarations, resource and icon packaging, embedded licenses, and the English word list. Rust and Kotlin verify the shared BIP-39 vectors. Android release verification inspects the packaged manifest, DEX, stripped native libraries and JNI retention. |
| Tests, fixtures, driver and shell tools | Flutter tests exercise native protocol replies, UI flow, camera rejection, overlap, and QR fixture rendering. JVM tests exercise hardware API policy through substitutes, vault formats, timeouts, cleanup ordering and frame bounds. Rust tests cover both pools, testnet binding, reviewed amounts, fixture bytes, and real signature verification. The isolated runner validates package identity, drives restart boundaries, and verifies the captured public signature response on the host. |

The 70-line and 100-column preferences admit framework composition, complete test scenarios,
fixed user text, and fixture literals. Idiomatic formatters control source layout. Generated
bindings, bundled binaries, upstream Cargokit, lockfiles and documentation retain their native
formats. The profile and release app manifests remove network permission. Actual camera,
Keystore and process lifecycle measurements require the Android runtime. The pinned fountain
decoder allocates during mixed reconstruction within the upstream input and session bounds.

### Reproduce host validation

```sh
dart format --line-length 100 --output=none --set-exit-if-changed \
  lib/main.dart lib/src/{app.dart,screens,security,theme,util,widgets} test integration_test test_driver
cargo fmt --manifest-path rust/Cargo.toml --check
java -jar /path/to/ktfmt-0.64-with-dependencies.jar --kotlinlang-style \
  --dry-run --set-exit-if-changed $(find android -name '*.kt' -o -name '*.kts')
for script in tool/*.sh; do bash -n "$script" || exit; done
git diff --check
```

The [README](../README.md#build-and-test) lists analysis, tests, APK builds, and release
verification. The [device runner](../tool/vault_device_test.sh) uses SDK `apkanalyzer` and
ADB. The [ktfmt CLI guide](https://kotlin.github.io/ktfmt/) describes the formatter used here.

## test(signer): record the initial migration run

Validation on 2026-12-12 used Flutter 3.50.1, Dart 3.14.0, Gradle 9.5.0, AGP 9.3.1,
and a Pixel 10a running GrapheneOS build 2026120600 (API 37, arm64-v8a). The OS build
reports its incremental build number and ships the GrapheneOS system App Store. The Android
vault reported StrongBox.

| Check | Result |
| --- | --- |
| Dart and Kotlin formatting, rustfmt, Bash syntax, diff whitespace | Passed for hand-written sources. |
| Flutter analysis and host tests | Clean analysis and 50 tests passed. The public optical-viewer test also passed with asset generation enabled. |
| Rust tests and Clippy | 75 Rust tests passed. Host and arm64 Android Clippy passed with warnings treated as errors. |
| Android JVM and Lint | 86 tests passed across 13 JVM suites. Android Lint reported zero errors and eight warnings using JDK 21. JDK 17 hit a Lint parser incompatibility in Flutter's integration test plugin. |
| APKs and release verification | Ordinary debug, profile and release APKs built, along with isolated smoke, auth, optical auth and bad-registration targets. The release verifier passed 39 checks. It compared the three packaged native ABIs against the Cargo output and confirmed R8 preserved the JNI names. |
| Physical device | Five Flutter Driver invocations passed. These covered the initial StrongBox smoke test, bad JNI registration, the two authenticated phases and the final post-erase smoke test. |

| Flow | Evidence |
| --- | --- |
| F1 | The device generated the public 24-word fixture, rejected a wrong quiz choice, accepted the three correct choices, and stayed empty after cancelling save. A fresh approval saved it with backup checked. The device erased that fixture and imported the separate BIP-39 phrase with its passphrase. |
| F2 | The second authenticated driver invocation opened the existing signer locked after a real process stop. It detected the lost view-key file, rejected an overlapping channel call, repaired the viewing key in two authenticated steps, and exported the same golden account. Home and reopen returned to the lock screen and required authentication. |
| F3 | Android camera and ZXing read the 29-frame signing batch and the 10-frame review fixture optically. Account export matched the existing golden UR parts. Host coverage exercised denied permission, malformed and oversized frames, duplicate and reordered frames, CRC failure and reset. |
| F4 | The mixed-pool review showed 250,000 zats sent, 740,000 zats change, 990,000 zats to the account, and a 20,000-zat fee. The cancelled signing attempt produced no response. After approval, the host decoded the device's returned UR and verified one Orchard and one Ironwood signature against their randomized verification keys and sighashes. Host regressions rejected unsupported networks and pools, out-of-range amounts and stale request or review digests. |
| F5 | Backup practice succeeded and recorded the new status. Keeping the signer left it present. Authenticated erase removed both keys and encrypted files. The next process checked hardware and rendered setup with an empty vault. JVM tests verified cleanup ordering and finish-callback suppression after injected failures. The original suite modeled marker state in memory. |
| F6 | The separate bad-registration APK refused seed work before prompting. The release checks verified aggregate and direct Gradle guards, offline manifest permissions, backup restrictions, the absence of self-test hooks, native fingerprints and R8. |

The first save-cancellation attempt was approved in Android. The isolated run was restarted.
Both expected cancellations in the successful run used ADB Back only after checking the
focused biometric dialog, exact disposable owner and active request. Android approvals,
optical presentation and the Home/reopen transition were supplied by the operator. The
isolated package was absent afterward and ADB still listed the ordinary signer package.

The APK used in the initial optical run had SHA-256
`64400b1400556db1f8d805b7ec9b0cc897c67bf4937ef099bf1e8f3dafad681e`.
The public response from that run had SHA-256
`cd2ed097ce9f8780425f7faaaf01bd33935aea59c9cc9dc078ce4aabf3d3e3d2`.
The cancellation guard also passed six shell cases covering its positive match and refusal
for the ordinary app, different request, different focus, missing dialog and missing session.

Device-credential return and an injected partial erase were exercised by the JVM
substitutes. The physical run exercised real biometric authentication and successful erase.
The remaining Android Lint warnings concern available dependency upgrades, the Flutter
launch resource qualifier, and suggestions to use KTX preferences editing. The synchronous
preferences calls in the erase flow expose the commit result for recovery.

## fix(signer): resolve the seven review findings

| Finding | Change and regression coverage |
| --- | --- |
| Setup account export | The setup flow enters the unlocked vault before opening the account route. Widget tests background the real setup route with a displayed QR and with an export reply still in flight. Both require a fresh unlock and fresh export. The Pixel suite checks the displayed golden QR before pressing Home and verifies the lock screen on return. |
| Lost authorization reply | The prompt and completion have separate deadlines. Dart retires stale replies and uses a direct native reconciliation request before sending new work. Widget tests cover an occupied native worker, a fresh unlock, a newer reservation receiving an older reply, and save and erase outcomes that require a complete status reply before another attempt. Mutations are never replayed automatically. |
| Partial erase in the UI | A committed erase shows recovery guidance. The gate refreshes after erase, after leaving Settings, and when backgrounding interrupts the UI. Widget tests cover cancellation before authorization and recovery from pending and completed deletion. |
| Key protection label | Empty setup reports the result of a disposable capability probe. Generation, import and save report the protection verified for the actual vault key. A widget test simulates a StrongBox probe followed by a TEE-backed key and checks the label after relock. |
| Mixed fountain frames | A 400-fragment mixed-only regression covers duplicate sequence numbers, redundant equations, the 256-frame limit, recovery from the original cycle, and reset. At the limit the scanner asks the operator to restart the Vizor animation. |
| Fixture ownership | The guarded runner generates a fresh run ID. The Android test channel claims an empty isolated vault and records the digest of the saved encrypted fixture before the restart phase. The loss-of-view-key hook verifies that digest before removing the view file. Test-only JVM coverage rejects absent or mismatched requests, interrupted runs and changed fixtures, and exercises a matching restart. |
| Erase recovery evidence | File-backed JVM tests reopen the coordinator after failure at marker creation, either key or file deletion, metadata commit and marker removal. They check corrupted markers, AtomicFile siblings, and that an authorized erase cannot carry forward to a newly provisioned signer. Keystore failures are simulated in those tests. |

The follow-up regressions cover the first resumed frame and the outgoing route transition.
Locking removes the route content in the first build, even while Navigator finishes the pop.
Vault routes disable transition snapshots so a reverse animation cannot paint cached pixels.
The same session boundary discards queued authentication before it can invoke Android. An
Android operation still preparing when the app backgrounds cannot prompt on return. For a
lost reply, Android invalidates the matching foreground operation and clears viewing keys
after the worker's queued work. The same cleanup clears the practice draft and pending repair
keys, including buffers published after the timeout. The operation gate reopens only after
worker cleanup succeeds, including when the Android reservation has already been released.

### Review validation on 2026-12-12

| Check | Result |
| --- | --- |
| Flutter and Dart | Analysis found no issues. All 58 host tests passed. The optical fixture viewer was also generated and tested. |
| Rust | All 76 host tests passed. Host and arm64 Android Clippy passed with warnings treated as errors. |
| Android JVM | The ordinary debug suite passed 94 tests in 14 suites. Both practice and repair buffer regressions verified zeroing before the gate reopened. |
| APKs and release verification | Ordinary debug, profile and release built. The four isolated APKs built, including both camera modes for the authenticated suite. The release verifier passed 39 checks for Gradle guards, the offline manifest, DEX isolation, three packaged native ABIs and R8/JNI retention. |
| Source checks | Dart, Kotlin and Rust format checks, Bash syntax and `git diff --check` passed. The self-test build wrapper refused direct device-test invocation. |
