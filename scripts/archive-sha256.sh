#!/bin/bash
# Prints the sha256 of a GitHub tag archive for the Homebrew formula, only when repeated fetches agree.
# Right after v0.1.3 was tagged, GitHub served its archive with two different hashes, so a single
# fetch can put a hash in the formula that `brew install` later rejects.
# Usage: scripts/archive-sha256.sh <tag> [fetches, default 5]
# ARCHIVE_FETCH_DELAY sets the seconds between fetches (default 5), so they do not all hit one cached copy.
set -euo pipefail

TAG="${1:?usage: scripts/archive-sha256.sh <tag> [fetches, default 5]}"
FETCHES="${2:-5}"
DELAY="${ARCHIVE_FETCH_DELAY:-5}"
REPO="${SNAPCLIP_REPO:-0xnicholasy/snapclip}"
URL="https://github.com/$REPO/archive/refs/tags/$TAG.tar.gz"

if ! [[ "$FETCHES" =~ ^[0-9]+$ ]] || [ "$FETCHES" -lt 2 ]; then
    echo "fetches must be a whole number of at least 2, got: $FETCHES" >&2
    exit 2
fi
if ! [[ "$DELAY" =~ ^[0-9]+$ ]]; then
    echo "ARCHIVE_FETCH_DELAY must be a whole number of seconds, got: $DELAY" >&2
    exit 2
fi

ARCHIVE="$(mktemp)"
trap 'rm -f "$ARCHIVE"' EXIT

hashes=()
for i in $(seq "$FETCHES"); do
    if [ "$i" -gt 1 ]; then sleep "$DELAY"; fi
    curl -fsSL -o "$ARCHIVE" "$URL"
    # An empty or truncated body would still hash consistently, so require a valid gzip stream.
    if ! gzip -t "$ARCHIVE" 2>/dev/null; then
        echo "fetch $i/$FETCHES: not a valid gzip archive ($(wc -c < "$ARCHIVE" | tr -d ' ') bytes)" >&2
        exit 1
    fi
    hash="$(shasum -a 256 "$ARCHIVE" | cut -d' ' -f1)"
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
