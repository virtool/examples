#!/usr/bin/env bash
# Shared configuration for the fixture blob store.
#
# Fixtures are stored content-addressed: each one is a tagged artifact whose tag
# is its own sha256, so the address and the integrity check are the same string.
# There is no way to ask for a fixture and silently receive different bytes.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MANIFEST="${MANIFEST:-$REPO_ROOT/manifest.json}"

# Local working copy of fixture bytes. Gitignored.
DATA_DIR="${DATA_DIR:-$REPO_ROOT/data}"

# Build context assembled by fetch.sh, consumed by the Dockerfile. Gitignored.
CONTEXT_DIR="${CONTEXT_DIR:-$REPO_ROOT/context}"

ORAS="${ORAS:-oras}"

# Recorded on every pushed artifact as org.opencontainers.image.source. GitHub
# uses it to link the package to this repository; without it the package is
# only reachable from the org-wide package list.
SOURCE_URL="${SOURCE_URL:-https://github.com/virtool/examples}"

die() {
	printf 'error: %s\n' "$*" >&2
	exit 1
}

require() {
	command -v "$1" >/dev/null 2>&1 ||
		die "$1 not found on PATH. Run through mise: mise exec -- $0"
}

# Bare hex sha256 of a file.
sha256_of() {
	sha256sum "$1" | cut -d' ' -f1
}

# Registry tag for a blob. Tags cannot contain ':', so sha256:<hex> becomes
# sha256-<hex>.
blob_tag() {
	printf 'sha256-%s' "$1"
}

store_ref() {
	printf '%s' "$(jq -r '.store' "$MANIFEST")"
}

image_ref() {
	printf '%s' "$(jq -r '.image' "$MANIFEST")"
}
