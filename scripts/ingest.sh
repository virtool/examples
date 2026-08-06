#!/usr/bin/env bash
# Record a local fixture in the manifest.
#
#   scripts/ingest.sh <local-file> <path-in-image>
#
# Computes the mechanical fields (size, sha256, and for gzip the decompressed
# size and sha256) and upserts an entry into manifest.json. Provenance is left
# for a human to write.
#
# If an entry already exists at this path and the bytes have CHANGED, the
# provenance and note are cleared rather than carried over. Stale provenance on
# a replaced fixture is the worst failure mode for an audit artefact: it reads
# as reviewed when nobody has reviewed it. The old values are printed so
# anything still true can be written back deliberately.
#
# Runs entirely offline. Pushing to the store is a separate step: scripts/push.sh

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require jq

[ $# -eq 2 ] || die "usage: $0 <local-file> <path-in-image>"

local_file="$1"
image_path="$2"

[ -f "$local_file" ] || die "no such file: $local_file"

case "$image_path" in
/* | *..*) die "path-in-image must be relative and must not contain '..': $image_path" ;;
esac

size="$(stat -c%s "$local_file")"
sha="$(sha256_of "$local_file")"

echo "hashing $local_file"
echo "  size    $size"
echo "  sha256  $sha"

# The gzip header carries an mtime, so recompressing identical data yields a
# different file hash. Recording the decompressed hash gives each fixture an
# identity that survives recompression -- this is exactly how we established
# that nuvs and pathoscope shipped the same read set under two different hashes.
content_json='null'
if [ "$(file -b --mime-type "$local_file")" = "application/gzip" ]; then
	content_size="$(gzip -dc "$local_file" | wc -c)"
	content_sha="$(gzip -dc "$local_file" | sha256sum | cut -d' ' -f1)"
	echo "  content size    $content_size"
	echo "  content sha256  $content_sha"
	content_json="$(jq -n \
		--argjson size "$content_size" \
		--arg sha "$content_sha" \
		'{encoding: "gzip", size: $size, sha256: $sha}')"
fi

existing_sha="$(jq -r --arg p "$image_path" \
	'.files[] | select(.path == $p) | .sha256 // empty' "$MANIFEST")"

reset=false
if [ -n "$existing_sha" ] && [ "$existing_sha" != "$sha" ]; then
	reset=true

	echo
	echo "WARNING: $image_path already exists in the manifest with different bytes."
	echo "  was  $existing_sha"
	echo "  now  $sha"
	echo
	echo "Provenance and note are being cleared because they describe the old file."
	echo "Previous values, for reference:"
	echo
	jq -r --arg p "$image_path" \
		'.files[] | select(.path == $p) | {provenance, note}' "$MANIFEST" |
		sed 's/^/  /'
	echo
	echo "This is a MAJOR version bump: an existing fixture's bytes changed, which"
	echo "invalidates every recorded expectation that depends on it."
	echo
fi

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT

jq \
	--arg path "$image_path" \
	--argjson size "$size" \
	--arg sha "$sha" \
	--argjson content "$content_json" \
	--argjson reset "$reset" \
	'
	def blank: {
		provenance: {
			kind: "unknown",
			upstream: null,
			upstream_verified: false,
			evidence: null
		},
		note: null
	};

	def fields: {path: $path, size: $size, sha256: $sha, content: $content};

	if any(.files[]; .path == $path)
	then .files |= map(
		if .path == $path
		then (if $reset then . + fields + blank else . + fields end)
		else . end)
	else .files += [fields + blank]
	end
	| .files |= sort_by(.path)
	' "$MANIFEST" >"$tmp"

mv "$tmp" "$MANIFEST"
trap - EXIT

echo "recorded $image_path in $(basename "$MANIFEST")"

if [ "$reset" = true ]; then
	echo "ACTION REQUIRED: write the provenance block for the new file, and bump"
	echo "manifest .version to the next major before releasing."
fi
