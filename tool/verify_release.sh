#!/usr/bin/env bash
# Verifies what a release build ships, for CI and before any release.
#
#   1. Self-test guard: Gradle refuses the Rust self-test cfg, and the
#      zignerVaultSelfTest property, in every build but the self-test debug build
#      (including aggregate tasks such as `assemble`, `build` and `bundle`).
#   2. Native library: for each ABI in the release APK, libsigner_core.so is the
#      release Cargo output. Its SHA-256 equals AGP's strip input
#      (merged_native_libs). Stripping it with the NDK's llvm-strip gives bytes
#      equal to AGP's stripped_native_libs and to the APK entry. The entry
#      contains none of the self-test names or markers.
#   3. R8: the NativeSigner keep rule is in the merged configuration, and the
#      class and its natives are kept under their own names (R8 seeds).
#
# Usage: tool/verify_release.sh [--no-build] [--skip-guards]
#   --no-build     check the existing build/ outputs instead of building release
#   --skip-guards  skip the Gradle dry runs of step 1
#
# Needs JAVA_HOME and ANDROID_HOME set as for any Android build.
set -euo pipefail

build=1
guards=1
for arg in "$@"; do
  case "$arg" in
    --no-build) build=0 ;;
    --skip-guards) guards=0 ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
: "${ANDROID_HOME:?set ANDROID_HOME to the Android SDK}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failures=0
fail() { echo "FAIL: $*" >&2; failures=$((failures + 1)); }
ok() { echo "ok:   $*"; }
# A missing hash tool aborts the run. sha runs in a subshell, so it cannot abort
# it; instead a file it cannot hash yields a unique value that matches nothing.
if command -v sha256sum >/dev/null; then hasher=(sha256sum)
elif command -v shasum >/dev/null; then hasher=(shasum -a 256)
else echo "need sha256sum or shasum" >&2; exit 1; fi
sha() {
  local out
  out=$("${hasher[@]}" "$1" 2>/dev/null) || out=""
  out=${out%% *}
  if [[ ${#out} -ne 64 ]]; then
    echo "could not hash $1" >&2
    out="unhashable-$1-$RANDOM$RANDOM"
  fi
  echo "$out"
}

# --- Release build ------------------------------------------------------------
if [[ $build -eq 1 ]]; then
  for var in CARGO_ENCODED_RUSTFLAGS CARGO_BUILD_RUSTFLAGS RUSTFLAGS ORG_GRADLE_PROJECT_zignerVaultSelfTest; do
    [[ -z "${!var:-}" ]] || { echo "unset $var before a release build" >&2; exit 1; }
  done
  flutter build apk --release
fi

apk=build/app/outputs/flutter-apk/app-release.apk
[[ -f $apk ]] || { echo "missing $apk" >&2; exit 1; }

# --- 1. Self-test guard -----------------------------------------------------
if [[ $guards -eq 1 ]]; then
  selftest_flags="--cfg"$'\x1f'"zigner_selftest"
  # expect <0|message> <description> <env...> -- <gradle args...>
  # A refusal counts only if Gradle printed the expected message.
  expect() {
    local want=$1 what=$2; shift 2
    local env=()
    while [[ $1 != -- ]]; do env+=("$1"); shift; done
    shift
    local got=0
    (cd android && env ${env[@]+"${env[@]}"} ./gradlew -q --dry-run "$@" \
      >"$work/gradle.log" 2>&1) || got=1
    if [[ $want == 0 && $got -eq 0 ]] || { [[ $want != 0 && $got -eq 1 ]] && grep -qF -- "$want" "$work/gradle.log"; }; then
      ok "guard: $what"
    else fail "guard: $what (exit $got)"; sed -n 1,20p "$work/gradle.log" >&2; fi
  }
  rust="CARGO_ENCODED_RUSTFLAGS=$selftest_flags"
  by_name="not the self-test debug build"
  by_property="applies only to the debug build"
  by_graph="Vault self-test settings apply only to the debug build"
  needs_cfg="requires its Rust cfg"
  expect 0 "self-test debug build is allowed" "$rust" -- assembleDebug -PzignerVaultSelfTest=true
  for task in assembleRelease assembleProfile bundleRelease; do
    expect "$by_name" "self-test cfg refused for $task" "$rust" -- "$task" -PzignerVaultSelfTest=true
    expect "$by_property" "self-test property refused for $task" -- "$task" -PzignerVaultSelfTest=true
  done
  # Aggregate tasks name no variant: only the scheduled-task guard catches them.
  for task in assemble build bundle; do
    expect "$by_graph" "self-test cfg refused for $task" "$rust" -- "$task" -PzignerVaultSelfTest=true
    expect "$by_name" "self-test cfg alone refused for $task" "$rust" -- "$task"
  done
  expect "$by_name" "self-test cfg refused for an ordinary debug build" "$rust" -- assembleDebug
  expect "$by_name" "self-test Cargo build flags refused for ordinary debug" \
    "CARGO_BUILD_RUSTFLAGS=--cfg zigner_selftest" -- assembleDebug
  expect "$needs_cfg" "self-test property alone refused for debug" -- assembleDebug -PzignerVaultSelfTest=true
  expect 0 "ordinary aggregate build is allowed" -- assemble
fi

# Check the manifest and DEX in the APK after Android's merge and optimization.
apkanalyzer="$ANDROID_HOME/cmdline-tools/latest/bin/apkanalyzer"
[[ -x $apkanalyzer ]] || { echo "Android SDK command-line tools are required" >&2; exit 1; }
"$apkanalyzer" manifest print "$apk" > "$work/manifest.xml"
if python3 - "$work/manifest.xml" <<'PY_MANIFEST'
import sys
import xml.etree.ElementTree as ET

root = ET.parse(sys.argv[1]).getroot()
android = "{http://schemas.android.com/apk/res/android}"
application = root.find("application")
expected = {
    "allowBackup": "false",
    "fullBackupContent": "false",
    "usesCleartextTraffic": "false",
}
for name, value in expected.items():
    if application.get(android + name) != value:
        sys.exit(f"release manifest must have {name}={value}")
if application.get(android + "debuggable", "false") != "false":
    sys.exit("release must not be debuggable")
if root.get("package") != "org.zcash.airgap.airgapped_zcash_signer":
    sys.exit("unexpected release application id")
state_permissions = {"android.permission.ACCESS_NETWORK_STATE", "android.permission.ACCESS_WIFI_STATE"}
forbidden = {
    "android.permission.INTERNET",
    "android.permission.CHANGE_NETWORK_STATE",
    "android.permission.CHANGE_WIFI_STATE",
}
permissions = {
    node.get(android + "name")
    for node in root
    if node.tag.startswith("uses-permission")
}
if permissions & forbidden:
    sys.exit(f"release declares forbidden network permissions: {permissions & forbidden}")
if state_permissions - permissions:
    sys.exit(f"missing connection indicator permissions: {state_permissions - permissions}")
PY_MANIFEST
then ok "release manifest has the production ID, offline permissions and backup restrictions"
else fail "release manifest validation"; fi
unzip -p "$apk" 'classes*.dex' > "$work/release.dex"
if LC_ALL=C grep -aqE 'SelfTestChannel|NativeFaults|org.zcash.zigner/self_test|dropViewFile|beginFixtureRun'     "$work/release.dex"; then
  fail "release DEX contains isolated test hooks"
else
  ok "release DEX excludes isolated test hooks"
fi

# --- 2. Native library --------------------------------------------------------
triple_for() {
  case "$1" in
    arm64-v8a) echo aarch64-linux-android ;;
    armeabi-v7a) echo armv7-linux-androideabi ;;
    x86_64) echo x86_64-linux-android ;;
    x86) echo i686-linux-android ;;
    *) return 1 ;;
  esac
}
strips=()
for candidate in "$ANDROID_HOME"/ndk/*/toolchains/llvm/prebuilt/*/bin/llvm-strip; do
  [[ -x $candidate ]] && strips+=("$candidate")
done
[[ ${#strips[@]} -gt 0 ]] || fail "no NDK llvm-strip under $ANDROID_HOME/ndk"

abis=$(unzip -Z1 "$apk" | sed -n 's#^lib/\([^/]*\)/libsigner_core\.so$#\1#p')
[[ -n $abis ]] || fail "the release APK has no libsigner_core.so"
for abi in $abis; do
  triple=$(triple_for "$abi") || { fail "$abi: unknown ABI"; continue; }
  cargo_out=build/signer_core/build/$triple/release/libsigner_core.so
  merged=build/app/intermediates/merged_native_libs/release/mergeReleaseNativeLibs/out/lib/$abi/libsigner_core.so
  stripped=build/app/intermediates/stripped_native_libs/release/stripReleaseDebugSymbols/out/lib/$abi/libsigner_core.so
  entry="$work/$abi-entry.so"
  unzip -p "$apk" "lib/$abi/libsigner_core.so" >"$entry"
  for f in "$cargo_out" "$merged" "$stripped"; do [[ -f $f ]] || fail "$abi: missing $f"; done
  [[ -f $cargo_out && -f $merged && -f $stripped ]] || continue

  if [[ $(sha "$cargo_out") == $(sha "$merged") ]]; then ok "$abi: strip input is the release Cargo output"
  else fail "$abi: merged_native_libs differs from the release Cargo output"; fi

  if [[ $(sha "$stripped") == $(sha "$entry") ]]; then ok "$abi: APK entry equals AGP's stripped library"
  else fail "$abi: APK entry differs from stripped_native_libs"; fi

  matched=""
  for strip in ${strips[@]+"${strips[@]}"}; do
    "$strip" --strip-unneeded "$cargo_out" -o "$work/$abi-restripped.so"
    if [[ $(sha "$work/$abi-restripped.so") == $(sha "$entry") ]]; then matched=$strip; break; fi
  done
  if [[ -n $matched ]]; then ok "$abi: re-stripping the Cargo output reproduces the APK entry ($(echo "$matched" | sed 's#.*/ndk/\([^/]*\)/.*#NDK \1#'))"
  else fail "$abi: no NDK llvm-strip reproduces the APK entry from the Cargo output"; fi

  clean=1
  for marker in setFault checkpointDone NativeFaults zigner-selftest-panic-marker ZSEED; do
    found=0
    LC_ALL=C grep -aqF -- "$marker" "$entry" || found=$?
    case $found in
      0) fail "$abi: APK library contains self-test string '$marker'"; clean=0 ;;
      1) ;;
      *) fail "$abi: could not search the APK library for '$marker'"; clean=0 ;;
    esac
  done
  [[ $clean -eq 0 ]] || ok "$abi: no self-test strings in the APK library"
done

# --- 3. R8 keep rule ----------------------------------------------------------
mapping_dir=build/app/outputs/mapping/release
signer=org.zcash.airgap.airgapped_zcash_signer.NativeSigner
if grep -qF -- "-keep class $signer { native <methods>; }" "$mapping_dir/configuration.txt" 2>/dev/null; then
  ok "R8: NativeSigner keep rule is in the merged configuration"
else fail "R8: NativeSigner keep rule missing from $mapping_dir/configuration.txt"; fi
if grep -qxF "$signer -> $signer:" "$mapping_dir/mapping.txt" 2>/dev/null; then
  ok "R8: NativeSigner keeps its name"
else fail "R8: NativeSigner was renamed or removed"; fi
for native in "int abiVersion()" "java.lang.String[] exportAccount(byte[],int)" \
  "java.lang.String[] signBatch(byte[],byte[],byte[],byte[],int)" \
  "byte[] deriveViewKeys(byte[],int)" "void loadViewKeys(byte[])" "void clearViewKeys()"; do
  if grep -qxF "$signer: $native" "$mapping_dir/seeds.txt" 2>/dev/null; then ok "R8: kept native $native"
  else fail "R8: native $native is not kept under its own name"; fi
done

if [[ $failures -gt 0 ]]; then
  echo "$failures check(s) failed" >&2
  exit 1
fi
echo "All release checks passed."
