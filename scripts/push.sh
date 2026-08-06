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

	# Skip only if the artifact is present *and* already carries the source
	# annotation. One pushed before that annotation existed is re-pushed to
	# link the package to the repository; the bytes are identical either way,
	# so this is safe to do at any time.
	if remote="$("$ORAS" manifest fetch "$store:$tag" 2>/dev/null)"; then
		if jq -e --arg u "$SOURCE_URL" \
			'.annotations["org.opencontainers.image.source"] == $u' \
			<<<"$remote" >/dev/null 2>&1; then
			echo "skip  $path (already in store)"
			continue
		fi
		echo "relink $path (adding source annotation)"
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
	#
	# The source annotation is what links the package to the repository on
	# GitHub. Without it the package floats at org level: it does not appear
	# under the repo, and it cannot inherit the repo's access settings.
	(
		cd "$(dirname "$local_file")" || exit 1
		"$ORAS" push --disable-path-validation \
			--annotation "org.opencontainers.image.source=$SOURCE_URL" \
			"$store:$tag" \
			"$(basename "$local_file"):application/octet-stream" >/dev/null
	)
done

echo "done"
