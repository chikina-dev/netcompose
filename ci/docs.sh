#!/usr/bin/env bash
set -euo pipefail

build() {
  cd docs
  npm ci
  npm run check
  npm run build
}

require_stable() {
  local latest
  latest=$(gh api "repos/$GITHUB_REPOSITORY/releases/latest" --jq .tag_name)
  if [[ "$GITHUB_REF_TYPE" == tag ]]; then
    [[ "$GITHUB_REF_NAME" == "$latest" ]]
  else
    [[ "$GITHUB_REF" == refs/heads/main ]]
    git diff --exit-code "$latest" HEAD -- Sources Tests Specifications Package.swift Package.resolved Makefile
  fi
}

case "${1:-}" in
  build) build ;;
  stable) require_stable ;;
  *) echo "Usage: $0 {build|stable}" >&2; exit 2 ;;
esac
