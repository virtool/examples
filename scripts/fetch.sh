#!/usr/bin/env bash
# Assemble the Docker build context from the blob store.
#
#   scripts/fetch.sh
#
# Pulls every fixture named in the manifest into context/data/<path> and
# verifies its sha256. This is the only way the build context is ever produced:
# the Dockerfile does no fetching, so a release is reproducible from the
# manifest alone.
#
# Reads from ghcr are anonymous. No credentials required.

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require jq
require "$ORAS"

store="$(store_ref)"

mkdir -p "$CONTEXT_DIR/data"

while read -r path sha size; do
	dest="$CONTEXT_DIR/data/$path"

	# Already present and correct: leave it alone. Makes reruns cheap.
	if [ -f "$dest" ] && [ "$(sha256_of "$dest")" = "$sha" ]; then
		echo "have  $path"
		continue
	fi

	tag="$(blob_tag "$sha")"
	echo "fetch $path <- $store:$tag"

	tmp="$(mktemp -d)"
	"$ORAS" pull -o "$tmp" "$store:$tag" >/dev/null ||
		{ rm -rf "$tmp"; die "failed to pull $path from $store:$tag"; }

	# Each artifact holds exactly one file, whatever it happens to be named.
	pulled="$(find "$tmp" -type f -print -quit)"
	[ -n "$pulled" ] || { rm -rf "$tmp"; die "$store:$tag contained no file"; }

	actual="$(sha256_of "$pulled")"
	if [ "$actual" != "$sha" ]; then
		rm -rf "$tmp"
		die "$path failed verification: expected $sha, got $actual"
	fi

	actual_size="$(stat -c%s "$pulled")"
	if [ "$actual_size" != "$size" ]; then
		rm -rf "$tmp"
		die "$path size mismatch: expected $size, got $actual_size"
	fi

	mkdir -p "$(dirname "$dest")"
	mv "$pulled" "$dest"
	chmod 0644 "$dest"
	rm -rf "$tmp"
done < <(jq -r '.files[] | "\(.path) \(.sha256) \(.size)"' "$MANIFEST")

echo "context ready at $CONTEXT_DIR"
