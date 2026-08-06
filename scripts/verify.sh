#!/usr/bin/env bash
# Verify a built image against the manifest.
#
#   scripts/verify.sh <image-ref>
#
# Checks that every file in the manifest is present in the image at the right
# path with the right sha256, and that the image contains nothing the manifest
# does not declare.
#
# The image is FROM scratch, so it has no shell to run a checksum in. This
# builds a throwaway alpine image that COPYs /data out of it -- which has the
# useful side effect of exercising the exact consumption contract consumers
# use, so a broken COPY --from fails here rather than in a workflow repo.

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require jq
require docker

[ $# -eq 1 ] || die "usage: $0 <image-ref>"

image="$1"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"; docker rmi -f "$verifier" >/dev/null 2>&1 || true' EXIT

verifier="examples-verify:$$"

cat >"$tmp/Dockerfile" <<EOF
FROM alpine:3.20
COPY --from=$image /data /data
EOF

echo "building verifier against $image"
docker build --quiet -t "$verifier" "$tmp" >/dev/null ||
	die "could not COPY --from=$image /data -- the consumption contract is broken"

expected_count="$(jq '.files | length' "$MANIFEST")"
actual_count="$(docker run --rm "$verifier" find /data -type f | wc -l)"

echo "files: expected $expected_count, image has $actual_count"

if [ "$expected_count" != "$actual_count" ]; then
	echo
	echo "undeclared files in the image:" >&2
	comm -13 \
		<(jq -r '.files[] | "/data/\(.path)"' "$MANIFEST" | sort) \
		<(docker run --rm "$verifier" find /data -type f | sort) >&2
	echo
	echo "declared but missing from the image:" >&2
	comm -23 \
		<(jq -r '.files[] | "/data/\(.path)"' "$MANIFEST" | sort) \
		<(docker run --rm "$verifier" find /data -type f | sort) >&2
	die "file count mismatch"
fi

echo "checking sha256 of every file"
jq -r '.files[] | "\(.sha256)  /data/\(.path)"' "$MANIFEST" |
	docker run --rm -i "$verifier" sha256sum -c - ||
	die "one or more files in $image do not match the manifest"

echo "verified: $image matches $(basename "$MANIFEST")"
