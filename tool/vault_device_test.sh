#!/usr/bin/env bash
# Builds isolated APKs, or drives one authorized GrapheneOS Pixel with those APKs.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${ANDROID_HOME:?set ANDROID_HOME to the Android SDK}"
analyzer="$ANDROID_HOME/cmdline-tools/latest/bin/apkanalyzer"
app_id=org.zcash.airgap.airgapped_zcash_signer.vault_test
output=build/device-test

verify_apk() {
  local apk=$1
  [[ -f $apk ]] || { echo "Missing $apk. Build the isolated APKs first." >&2; return 1; }
  local actual
  actual=$("$analyzer" manifest application-id "$apk")
  [[ $actual == "$app_id" ]] || { echo "Refusing APK with application ID $actual" >&2; return 1; }
  [[ $("$analyzer" manifest debuggable "$apk") == true ]]
}

build_apk() {
  local suite=$1
  shift
  local apk="$output/$suite.apk"
  if [[ ${1:-} == --dart-define=ZIGNER_OPTICAL_CAMERA=true ]]; then
    apk="$output/$suite-optical.apk"
  fi
  local -a cfg=()
  if [[ $suite == bad_registration ]]; then cfg=(--bad-registration); fi
  tool/vault_selftest.sh ${cfg[@]+"${cfg[@]}"} build apk --debug \
    --target-platform android-arm64 --target "integration_test/vault_${suite}_test.dart" "$@"
  verify_apk build/app/outputs/flutter-apk/app-debug.apk
  cp build/app/outputs/flutter-apk/app-debug.apk "$apk"
  echo "Verified isolated APK $apk"
}

cancel_isolated_biometric() {
  "${adb_cmd[@]}" shell '
    owner=org.zcash.airgap.airgapped_zcash_signer.vault_test
    current=$(dumpsys fingerprint | grep -F "Current operation:")
    case "$current" in *AuthenticationClient*"owner=$owner,"*) ;; *) exit 1 ;; esac
    session=$(dumpsys biometric | grep "^CurrentSession:")
    request=$(printf "%s\n" "$current" | sed -n "s/.*requestId=\([0-9]*\),.*/\1/p")
    test -n "$request" || exit 1
    case "$session" in *"requestId: $request") ;; *) exit 1 ;; esac
    windows=$(dumpsys window displays)
    focused=$(printf "%s\n" "$windows" | grep "mFocusedApp=")
    case "$focused" in
      *"$owner/org.zcash.airgap.airgapped_zcash_signer.MainActivity "*) ;;
      *) exit 1 ;;
    esac
    window=$(printf "%s\n" "$windows" | grep "mCurrentFocus=")
    case "$window" in *" BiometricPrompt}") ;; *) exit 1 ;; esac
    input keyevent KEYCODE_BACK
  '
}

watch_cancellations() {
  local driver_pid=$1 log=$2 marker poll
  for marker in 'Cancel the first save prompt.' 'Cancel the first signing prompt.'; do
    while kill -0 "$driver_pid" 2>/dev/null && ! grep -Fq "$marker" "$log"; do sleep 1; done
    for ((poll = 0; poll < 40; poll++)); do
      kill -0 "$driver_pid" 2>/dev/null || return 0
      if cancel_isolated_biometric; then
        echo "Cancelled the verified isolated biometric prompt for: $marker"
        break
      fi
      sleep 0.5
    done
    if [[ $poll -eq 40 ]]; then
      echo "Could not verify the biometric window and owner. Manual cancellation is required." >&2
    fi
  done
}

drive() {
  local suite=$1 apk=$2 keep=$3
  verify_apk "$apk"
  local -a command=(flutter drive --no-pub --debug --use-application-binary "$apk"
    --driver test_driver/integration_test.dart --target "integration_test/vault_${suite}_test.dart"
    -d "$serial" "$keep")
  if [[ $suite != auth || ${ZIGNER_AUTO_CANCEL:-false} != true ]]; then
    "${command[@]}"
    return
  fi
  local log="$response_work/driver.log" driver_pid monitor status=0
  : > "$log"
  "${command[@]}" > >(tee "$log") 2>&1 &
  driver_pid=$!
  watch_cancellations "$driver_pid" "$log" &
  monitor=$!
  wait "$driver_pid" || status=$?
  kill "$monitor" 2>/dev/null || true
  wait "$monitor" 2>/dev/null || true
  return "$status"
}

set_fixture_phase() {
  local phase=$1
  printf '%s %s\n' "$phase" "$run_id" |
    "${adb_cmd[@]}" shell -T "run-as $app_id sh -c 'mkdir -p files && cat > files/fixture-run-request'"
}

case "${1:-}" in
  build)
    mkdir -p "$output"
    build_apk smoke
    build_apk auth
    build_apk bad_registration
    if [[ "${2:-}" == --optical ]]; then
      flutter test test/fixture_qr_test.dart --no-pub --dart-define=ZIGNER_WRITE_OPTICAL_FIXTURE=true
      build_apk auth --dart-define=ZIGNER_OPTICAL_CAMERA=true
    fi
    ;;
  run)
    serial=${2:?specify the authorized Pixel serial}
    adb_cmd=("$ANDROID_HOME/platform-tools/adb" -s "$serial")
    [[ $("${adb_cmd[@]}" get-state) == device ]]
    build_id=$("${adb_cmd[@]}" shell getprop ro.build.version.incremental | tr -d '\r')
    model=$("${adb_cmd[@]}" shell getprop ro.product.model | tr -d '\r')
    abi=$("${adb_cmd[@]}" shell getprop ro.product.cpu.abi | tr -d '\r')
    graphene=$("${adb_cmd[@]}" shell pm list packages -s app.grapheneos.apps | tr -d '\r')
    if [[ $model != Pixel* || $abi != arm64-v8a || ! $build_id =~ ^[0-9]{10}$ ||
        $graphene != "package:app.grapheneos.apps" ]]; then
      echo "Expected an arm64 GrapheneOS Pixel with the GrapheneOS system App Store" >&2
      exit 1
    fi
    echo "Device: $model, GrapheneOS build $build_id ($abi)"
    packages=$("${adb_cmd[@]}" shell pm list packages -u "$app_id" | tr -d '\r')
    if [[ -n $packages ]]; then
      echo "The isolated test package is already present. Use a fresh isolated installation." >&2
      exit 1
    fi
    auth="$output/auth.apk"
    if [[ "${3:-}" == --optical ]]; then auth="$output/auth-optical.apk"; fi
    verify_apk "$output/smoke.apk"
    if [[ "${3:-}" != --smoke-only ]]; then
      verify_apk "$auth"
      verify_apk "$output/bad_registration.apk"
    fi
    # From here on, the only installed or removed ID is the previously absent test app.
    response_work="$(mktemp -d)"
    export ZIGNER_DEVICE_RESPONSE_DIR="$response_work"
    cleanup() {
      local installed
      installed=$("${adb_cmd[@]}" shell pm path "$app_id" 2>/dev/null || true)
      if [[ $installed == package:* ]]; then "${adb_cmd[@]}" uninstall "$app_id"; fi
      rm -rf "$response_work"
    }
    trap cleanup EXIT
    drive smoke "$output/smoke.apk" --no-keep-app-running
    if [[ "${3:-}" == --smoke-only ]]; then exit 0; fi
    drive bad_registration "$output/bad_registration.apk" --no-keep-app-running
    run_id=$(openssl rand -hex 16)
    "${adb_cmd[@]}" install -t "$auth"
    set_fixture_phase start
    drive auth "$auth" --keep-app-running
    response="$response_work/integration_response_data.json"
    [[ -s $response ]] || { echo "The signed fixture response is missing" >&2; exit 1; }
    ZIGNER_DEVICE_RESPONSE_FILE="$response" cargo test --locked --manifest-path rust/Cargo.toml \
      mixed_device_fixture_checks_both_pools -- --nocapture
    cp "$response" "$output/device-response.json"
    "${adb_cmd[@]}" shell am force-stop "$app_id"
    set_fixture_phase restart
    drive auth "$auth" --keep-app-running
    "${adb_cmd[@]}" shell am force-stop "$app_id"
    drive smoke "$output/smoke.apk" --no-keep-app-running
    ;;
  *)
    echo "Usage: $0 build [--optical] | run PIXEL_SERIAL [--optical|--smoke-only]" >&2
    exit 2
    ;;
esac
