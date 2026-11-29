#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Publish build outputs as a prerelease of this repository.
# Usage: publish-release.sh <tag> <title> <notes-file> <file>...
# GitHub release assets must be smaller than 2 GiB. A file at or over SPLIT_BYTES (default 2000 MiB) is
# uploaded as <file>.part00, <file>.part01, ... and a note in the release says how to join them; its
# .sha256 always describes the joined file. Needs: gh (GH_TOKEN), GITHUB_REPOSITORY, GITHUB_SHA.
set -euo pipefail

die() { echo "ERROR: $*" >&2; exit 1; }
[ $# -ge 4 ] || die "usage: $0 <tag> <title> <notes-file> <file>..."
tag=$1 title=$2 notes=$3
shift 3
: "${SPLIT_BYTES:=2097152000}"
[ -n "${GITHUB_REPOSITORY:-}" ] || die "GITHUB_REPOSITORY is not set"

assets=()
split_any=0
for f in "$@"; do
  [ -s "$f" ] || die "$f is missing or empty"
  if [ "$(stat -c %s "$f")" -ge "$SPLIT_BYTES" ]; then
    split -d -a 2 -b "$SPLIT_BYTES" "$f" "$f.part"
    rm -f "$f"
    assets+=("$f".part*)
    split_any=1
    echo "split $f into $(ls "$f".part* | wc -l) parts"
  else
    assets+=("$f")
  fi
done
if ((split_any)); then
  {
    echo
    echo "Files of 2000 MiB or more are split into \`.partNN\` assets (GitHub limits an asset to 2 GiB). Join them before use:"
    echo '`cat <file>.part* > <file> && sha256sum -c <file>.sha256`'
  } >> "$notes"
fi

gh release create "$tag" --repo "$GITHUB_REPOSITORY" --target "${GITHUB_SHA:-main}" --prerelease \
  --title "$title" --notes-file "$notes" "${assets[@]}"
echo "published $tag: ${assets[*]}"
