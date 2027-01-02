#!/usr/bin/env bash
set -euo pipefail
# Attach packages to a draft release. Installed apps hold the hashes of a
# published one, so its files are only ever read back and checked.
#
#   upload-release-packages.sh reuse  <tag> <dir>   before generating manifests
#   upload-release-packages.sh upload <tag> <dir>   after generating them
MODE="$1" TAG="$2" ASSETS="$3"
is_draft="$(gh release view "$TAG" --repo "$GITHUB_REPOSITORY" --json isDraft --jq .isDraft)"
case "$is_draft" in
  true | false) ;;
  *) echo "Could not tell whether $TAG is published." >&2; exit 1 ;;
esac

case "$MODE" in
  reuse)
    if [ "$is_draft" = "true" ]; then exit 0; fi
    # Start empty, so a rebuilt package cannot stand in for a missing one.
    rm -rf "$ASSETS"
    mkdir -p "$ASSETS"
    gh release download "$TAG" --repo "$GITHUB_REPOSITORY" --dir "$ASSETS"
    cd "$ASSETS"
    if ! sha256sum --check --strict --quiet SHA256SUMS; then
      echo "$TAG is published, but its packages are missing or changed. Release a new version instead." >&2
      exit 1
    fi
    ;;
  upload)
    if [ "$is_draft" = "false" ]; then
      echo "$TAG is already published; leaving its packages as they are."
      exit 0
    fi
    (cd "$ASSETS" && rm -f SHA256SUMS && sha256sum -- *) > "$ASSETS.sums"
    mv "$ASSETS.sums" "$ASSETS/SHA256SUMS"
    gh release upload "$TAG" "$ASSETS"/* --clobber --repo "$GITHUB_REPOSITORY"
    ;;
  *) echo "Unknown mode: $MODE" >&2; exit 1 ;;
esac
