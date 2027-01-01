#!/usr/bin/env bash
set -euo pipefail

for script in ci/*.sh; do
  bash -n "$script"
done

# Keep event selection testable without GitHub or the Swift toolchain.
output=$(mktemp)
trap 'rm -f "$output"' EXIT
GITHUB_EVENT_NAME=push GITHUB_OUTPUT="$output" ci/verify.sh scope
printf 'required=true\n' | cmp - "$output"
: > "$output"
GITHUB_EVENT_NAME=workflow_dispatch GITHUB_OUTPUT="$output" ci/verify.sh scope
printf 'required=true\nextended=true\n' | cmp - "$output"
