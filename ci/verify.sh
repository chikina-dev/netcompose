#!/usr/bin/env bash
set -euo pipefail

source "$(dirname "$0")/environment.sh"

scope() {
  case "$GITHUB_EVENT_NAME" in
    schedule)
      previous=$(gh api "repos/$GITHUB_REPOSITORY/actions/workflows/ci.yml/runs?event=schedule&status=success&per_page=1" --jq '.workflow_runs[0].head_sha // ""')
      if [[ "$previous" == "$GITHUB_SHA" ]]; then exit 0; fi
      echo "extended=true" >> "$GITHUB_OUTPUT" ;;
    workflow_dispatch) printf 'required=true\nextended=true\n' >> "$GITHUB_OUTPUT" ;;
    *) echo "required=true" >> "$GITHUB_OUTPUT" ;;
  esac
}

toolchain() {
  mkdir -p "$NETCOMPOSE_EVIDENCE"
  xcodebuild -version | tee "$RUNNER_TEMP/xcode-version"
  echo "build=$(awk '/Build version/ {print $3}' "$RUNNER_TEMP/xcode-version")" >> "$GITHUB_OUTPUT"
  write_environment > "$NETCOMPOSE_EVIDENCE/environment.txt"
}

extended() {
  make extended
  write_extended_environment > verification/extended/complete.txt
}

core() {
  if [[ "$(uname -m)" == arm64 && "$(sysctl -n kern.hv_support 2>/dev/null || true)" == 1 ]]; then
    make integration SUITE=Core
  else
    echo "Core skipped because virtualization is unavailable. Release still requires Core." >> "$GITHUB_STEP_SUMMARY"
  fi
}

summary() {
  for summary in verification/*.summary verification/extended/*.summary; do
    [[ -f "$summary" ]] || continue
    sed 's/^/    /' "$summary" >> "$GITHUB_STEP_SUMMARY"
  done
}

models() {
  make lint
  key=$(make model-key)
  echo "key=$key" >> "$GITHUB_OUTPUT"
}

check() {
  make check
  make check-evidence
}

case "${1:-}" in
  models) models ;;
  check) check ;;
  scope) scope ;;
  toolchain) toolchain ;;
  extended) extended ;;
  core) core ;;
  summary) summary ;;
  *) echo "Usage: $0 {scope|toolchain|models|check|extended|core|summary}" >&2; exit 2 ;;
esac
