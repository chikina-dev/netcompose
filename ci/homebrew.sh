#!/usr/bin/env bash
set -euo pipefail

inspect() {
  cd "$RUNNER_TEMP"
  tag=$(gh api "repos/$GH_REPO/releases/latest" --jq .tag_name)
  [[ "$tag" =~ ^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]
  archive=netcompose-macos-arm64.tar.gz
  gh release download "$tag" --pattern "$archive" --pattern "$archive.sha256"
  digest=$(sha256sum "$archive" | cut -d ' ' -f 1)
  grep -Fxq "$digest  $archive" "$archive.sha256"
  echo "TAG=$tag" >> "$GITHUB_ENV"
  echo "DIGEST=$digest" >> "$GITHUB_ENV"
  echo "ASSET_URL=https://github.com/$GH_REPO/releases/download/$tag/$archive" >> "$GITHUB_ENV"
}

update() {
  cd "$GITHUB_WORKSPACE/tap"
  formula=Formula/netcompose.rb
  sed -i -e "s|^  url .*|  url \"$ASSET_URL\"|" \
         -e "s|^  sha256 .*|  sha256 \"$DIGEST\"|" "$formula"
  grep -Fxq "  url \"$ASSET_URL\"" "$formula"
  grep -Fxq "  sha256 \"$DIGEST\"" "$formula"
  ruby -c "$formula"

  if git diff --quiet -- "$formula"; then
    git push --dry-run origin HEAD:main
    echo "Formula already matches $TAG"
    exit 0
  fi

  git config user.name 'github-actions[bot]'
  git config user.email '41898282+github-actions[bot]@users.noreply.github.com'
  git add "$formula"
  git commit -m "Update netcompose to $TAG"
  git push origin HEAD:main
}

case "${1:-}" in
  inspect) inspect ;;
  update) update ;;
  *) echo "Usage: $0 {inspect|update}" >&2; exit 2 ;;
esac
