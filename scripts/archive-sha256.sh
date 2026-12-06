#!/bin/bash
# Prints the sha256 of a GitHub tag archive for the Homebrew formula, only when repeated fetches agree.
# Right after v0.1.3 was tagged, GitHub served its archive with two different hashes, so a single
# fetch can put a hash in the formula that `brew install` later rejects.
# Usage: scripts/archive-sha256.sh <tag> [fetches, default 5]
set -euo pipefail

TAG="${1:?usage: scripts/archive-sha256.sh <tag> [fetches, default 5]}"
FETCHES="${2:-5}"
REPO="${SNAPCLIP_REPO:-0xnicholasy/snapclip}"
URL="https://github.com/$REPO/archive/refs/tags/$TAG.tar.gz"

if ! [[ "$FETCHES" =~ ^[0-9]+$ ]] || [ "$FETCHES" -lt 2 ]; then
    echo "fetches must be a whole number of at least 2, got: $FETCHES" >&2
    exit 2
fi

hashes=()
for i in $(seq "$FETCHES"); do
    hash="$(curl -fsSL "$URL" | shasum -a 256 | cut -d' ' -f1)"
    echo "fetch $i/$FETCHES: $hash" >&2
    hashes+=("$hash")
done

distinct="$(printf '%s\n' "${hashes[@]}" | sort -u)"
if [ "$(printf '%s\n' "$distinct" | wc -l | tr -d ' ')" -ne 1 ]; then
    echo "Unstable: $URL returned more than one hash. Wait and rerun, or attach a release asset" >&2
    echo "(stable bytes) and point the formula url at it instead of the generated archive." >&2
    exit 1
fi

echo "url \"$URL\""
echo "sha256 \"$distinct\""
