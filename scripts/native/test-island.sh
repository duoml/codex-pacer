#!/bin/bash
set -euo pipefail
task_root="$(cd "$(dirname "$0")/../.." && pwd)"
task_build="$(mktemp -d /private/tmp/codex-pacer-island-test.XXXXXX)"
mkdir -p "$task_build/native"
source "$task_root/scripts/native/swiftpm-environment.sh"
rsync -a --exclude=.build --exclude=.swiftpm "$task_root/native/" "$task_build/native/"
# The app hides the modules this build leaves out; the upstream suites test them, so the test run lists all.
export PACER_SHOW_ALL_MODULES=1
if [[ -n "${TEST_FILTER:-}" ]]; then task_swift_flags+=(--filter "$TEST_FILTER"); fi
swift test "${task_swift_flags[@]}"
printf 'Test directory: %s\n' "$task_build"
