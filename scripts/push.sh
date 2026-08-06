#!/usr/bin/env bash
# Push every fixture named in the manifest to the content-addressed blob store.
#
#   scripts/push.sh [path-in-image ...]
#
# With no arguments, pushes everything in the manifest. Blobs already present in
# the store are skipped, so this is safe to re-run and cheap when only one
# fixture is new.
#
# Requires a token with write:packages. Authenticate with:
#
#   echo $TOKEN | oras login ghcr.io -u <user> --password-stdin
#
# Reading is anonymous; only this script needs credentials.

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require jq
require "$ORAS"

store="$(store_ref)"

if [ $# -gt 0 ]; then
	paths=("$@")
else
	mapfile -t paths < <(jq -r '.files[].path' "$MANIFEST")
fi

for path in "${paths[@]}"; do
	entry="$(jq -e --arg p "$path" '.files[] | select(.path == $p)' "$MANIFEST")" ||
		die "$path is not in the manifest"

	sha="$(jq -r '.sha256' <<<"$entry")"
	tag="$(blob_tag "$sha")"
	local_file="$DATA_DIR/$path"

	if "$ORAS" manifest fetch "$store:$tag" >/dev/null 2>&1; then
		echo "skip  $path (already in store)"
		continue
	fi

	[ -f "$local_file" ] || die "$path is in the manifest but missing locally at $local_file"

	# Verify before upload. Pushing bytes that disagree with the manifest would
	# poison the store with a blob stored under the wrong address.
	actual="$(sha256_of "$local_file")"
	[ "$actual" = "$sha" ] ||
		die "$path hash mismatch: manifest says $sha, file is $actual"

	echo "push  $path -> $store:$tag"

	# oras records the path it was given, so push from the file's directory to
	# keep the stored name a bare basename.
	(
		cd "$(dirname "$local_file")" || exit 1
		"$ORAS" push --disable-path-validation \
			"$store:$tag" \
			"$(basename "$local_file"):application/octet-stream" >/dev/null
	)
done

echo "done"
