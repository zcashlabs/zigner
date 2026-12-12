#!/usr/bin/env bash
# Builds and runs the isolated vault self-test app (`.vault_test`, debug only)
# with the Rust self-test hooks compiled in. This is the only supported way to
# build that variant: Gradle refuses the hooks in any other build, and Rust
# refuses them in optimized builds.
#
# Usage:
#   tool/vault_selftest.sh [--bad-registration] build [flutter build args...]
# Examples:
#   tool/vault_device_test.sh run <device> --optical
#   tool/vault_selftest.sh build apk --debug
#   tool/vault_selftest.sh --bad-registration build apk --debug
set -euo pipefail

cfg=zigner_selftest
if [[ "${1:-}" == "--bad-registration" ]]; then
  cfg=zigner_selftest_bad_registration
  shift
fi
if [[ "${1:-}" != build ]]; then
  echo "Build the isolated APK here. Run device tests with tool/vault_device_test.sh." >&2
  exit 2
fi

# Cargo's encoded form separates arguments with the 0x1f unit separator.
export CARGO_ENCODED_RUSTFLAGS="--cfg"$'\x1f'"$cfg"
export ORG_GRADLE_PROJECT_zignerVaultSelfTest=true
cd "$(dirname "$0")/.."
exec flutter "$@"
