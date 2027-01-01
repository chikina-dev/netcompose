#!/usr/bin/env bash
set -euo pipefail

stable() {
  stable=$(gh api "repos/$GITHUB_REPOSITORY/releases/latest" --jq .tag_name)
  if [[ "$GITHUB_REF_TYPE" == tag ]]; then
    [[ "$GITHUB_REF_NAME" == "$stable" ]]
  else
    [[ "$GITHUB_REF" == refs/heads/main ]]
    git diff --exit-code "$stable" HEAD -- Sources Tests Specifications Package.swift Package.resolved Makefile
  fi
}

case "${1:-}" in
  stable) stable ;;
  *) echo "Usage: $0 {stable}" >&2; exit 2 ;;
esac
