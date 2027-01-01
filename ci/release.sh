#!/usr/bin/env bash
set -euo pipefail

source "$(dirname "$0")/environment.sh"

tag() {
  [[ "$TAG" =~ ^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]
  if [[ "$GITHUB_EVENT_NAME" == workflow_dispatch ]]; then
    [[ "$GITHUB_REF" == refs/heads/main ]]
    git checkout --detach "refs/tags/$TAG"
  fi
  git merge-base --is-ancestor HEAD origin/main
}

reuse() {
  sha=$(git rev-parse HEAD)
  runs="repos/$GITHUB_REPOSITORY/actions/workflows/ci.yml/runs"
  result=$(gh api "$runs?branch=main&event=push&head_sha=$sha&per_page=1" --jq '.workflow_runs[0] // {}')
  status=$(jq -r '.conclusion // .status // "missing"' <<< "$result")
  case "$status" in
    success)
      run=$(jq -r '.id' <<< "$result")
      write_environment > "$RUNNER_TEMP/environment.txt"
      if git diff --quiet HEAD -- Makefile &&
        gh run download "$run" -n verification -D "$RUNNER_TEMP/baseline" &&
        make check-evidence NETCOMPOSE_EVIDENCE="$RUNNER_TEMP/baseline" &&
        cmp "$RUNNER_TEMP/environment.txt" "$RUNNER_TEMP/baseline/environment.txt"; then
        echo "verified=true" >> "$GITHUB_OUTPUT"
        echo "Reusing successful main CI for $sha"
        exit 0
      fi
      echo "Verification evidence missing or build conditions changed"
      ;;
    missing) echo "No main CI run for $sha" ;;
    *) echo "::error::CI for $sha is $status. Retry after it passes."; exit 1 ;;
  esac
}

extended() {
  sha=$(git rev-parse HEAD)
  proof="$RUNNER_TEMP/extended.txt"
  write_extended_environment > "$proof"
  runs="repos/$GITHUB_REPOSITORY/actions/workflows/ci.yml/runs"
  candidates=$(gh api "$runs?branch=main&head_sha=$sha&status=success&per_page=15" \
    --jq '.workflow_runs[] | select(.event == "schedule" or .event == "workflow_dispatch") | .id' || true)
  for run in $candidates; do
    directory="$RUNNER_TEMP/extended-$run"
    if gh run download "$run" -n verification -D "$directory" &&
      cmp -s "$proof" "$directory/extended/complete.txt"; then
      echo "Reusing extended exploration from CI run $run"
      exit 0
    fi
  done
  make extended
}

publish() {
  sha256sum --check "$ARCHIVE.sha256"
  tag="$TAG"
  latest=$(gh release list --exclude-drafts --exclude-pre-releases --limit 1 --json tagName --jq '.[0].tagName // empty')
  if [[ -n "$latest" && "$(printf '%s\n' "$tag" "$latest" | sort -V | tail -1)" != "$tag" ]]; then
    echo "::error::Refusing to replace $latest with $tag"
    exit 1
  fi

  if ! gh release view "$tag" >/dev/null 2>&1; then
    gh release create "$tag" "$ARCHIVE" "$ARCHIVE.sha256" --verify-tag \
      --title "netcompose $tag" --generate-notes \
      --notes "Apple Silicon · macOS 26+ · [Homebrew installation](https://github.com/$GITHUB_REPOSITORY#インストール)"
  fi

  # A retry must never publish a checksum for a different build.
  gh release download "$tag" --pattern "$ARCHIVE" --dir published
  cmp "$ARCHIVE" "published/$ARCHIVE"
}

case "${1:-}" in
  tag) tag ;;
  reuse) reuse ;;
  extended) extended ;;
  publish) publish ;;
  *) echo "Usage: $0 {tag|reuse|extended|publish}" >&2; exit 2 ;;
esac
