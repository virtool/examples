# examples

Example input data for Virtool workflow tests, published as a data-only
container image at `ghcr.io/virtool/examples`.

This repository holds **workflow-agnostic inputs** — subtractions as FASTA,
reads as FASTQ, references as index files. It deliberately does not hold
per-workflow fixture trees. Tests build what they need from these inputs
(Bowtie2 indexes, alignments) and cache the results themselves.

## No fixture bytes are committed here

The payload only grows, so git is the wrong store for it. Bytes live in a
content-addressed blob store in ghcr, keyed by sha256, and `manifest.json`
describes what the image contains. The address of a blob *is* the hash of its
contents, so there is no way to ask for a fixture and silently receive
different bytes.

`.gitignore` blocks the data by directory and by extension. If you find
yourself fighting it, you are about to commit something that should be
ingested instead.

## Layout

Inside the image, everything lives under `/data`:

```
/data/subtractions/arabidopsis_thaliana.fa.gz
/data/subtractions/fragaria_vesca.fa.gz
/data/subtractions/prunus_persica.fa.gz
/data/subtractions/solanum_lycopersicum.fa.gz
```

Locally, `data/` mirrors that tree and is where you put a fixture before
ingesting it. `context/` is the assembled build context and is disposable.

## Consuming the image

In a **test stage only**, never in a stage a production image is built from:

```dockerfile
WORKDIR /app
COPY --from=ghcr.io/virtool/examples:1.0.0 /data/subtractions ./example/subtractions
```

Pin a full three-part version. Never `latest` — a fixture change must be a
reviewable diff in the consuming repository, not a silent retag.

## Versioning

- Bump the **minor** version when fixtures are added.
- Bump the **major** version when an existing fixture's bytes change or a path
  moves. A fixture whose bytes change invalidates every recorded expectation
  that depends on it, so it is a breaking change by definition.
- Within a major version, a file at a given path always has the same sha256.
- The image digest is published in the release notes, so a consumer that wants
  immutability can pin `examples@sha256:…`.

`manifest.json` carries a `version` field and the release workflow refuses to
publish unless it matches the git tag. That binding is what stops a rebuild of
an old tag against a newer manifest from quietly publishing different content
under a reference consumers have pinned.

Old releases stay rebuildable indefinitely. Blobs are addressed by their own
hash, so replacing a fixture writes a new blob rather than overwriting one --
`git checkout v1.0.0 && scripts/fetch.sh && docker build` reproduces the
original image years later.

## Working on it

Requires `mise` (pins `oras` and `shellcheck`) and Docker.

Add a fixture:

```bash
mise exec -- scripts/ingest.sh data/subtractions/new_host.fa.gz subtractions/new_host.fa.gz
# then write the provenance block the script left blank
mise exec -- scripts/push.sh subtractions/new_host.fa.gz
```

Replace an existing fixture with different bytes and `ingest.sh` clears its
provenance and note rather than carrying them over, printing the old values so
anything still true can be written back deliberately. Provenance that survives
a byte change reads as reviewed when nobody reviewed it, which is the one
failure mode an audit artefact cannot have.

Build and check the image:

```bash
mise exec -- scripts/fetch.sh          # pull + verify every blob into context/
docker build -t ghcr.io/virtool/examples:1.0.0 .
mise exec -- scripts/verify.sh ghcr.io/virtool/examples:1.0.0
```

`fetch.sh` skips blobs already present and correct, so reruns are cheap.
`verify.sh` checks every file in the image against the manifest by sha256 and
fails on anything undeclared or missing — the truncated-versus-full index swap
that motivated this repository is exactly the kind of error that reads correct
by eye. It works by building a throwaway image that `COPY --from`s `/data`,
so it exercises the real consumption contract at the same time.

Reading from the store is anonymous; only `push.sh` needs credentials, and it
needs a token with `write:packages`:

```bash
echo "$TOKEN" | oras login ghcr.io -u <user> --password-stdin
```

## Releasing

1. Bump `.version` in `manifest.json`.
2. Commit, then tag `v<version>` and push the tag.

`.github/workflows/release.yaml` asserts the tag matches the manifest, fetches
and verifies every blob, builds, verifies the image against the manifest, and
only then pushes `X.Y.Z`, `X.Y`, `X` and `latest`. Verification happens before
any push because a published tag is immutable in practice — consumers pin it,
so a bad release cannot be taken back.

CI on pull requests is cheap and does not build: it validates the manifest,
lints the scripts, and confirms every blob named in the manifest already
resolves in the store, which catches a manifest entry committed without
running `push.sh`.

## The manifest

`manifest.json` is the authority on what the image contains and the artefact
that answers "what is our subtraction fixture" in an audit. Each entry records
path, size, sha256, and provenance.

Two fields are worth explaining:

**`content`** records the sha256 and size of the *decompressed* stream. A gzip
header carries an mtime, so recompressing identical data produces a different
file hash — this is not hypothetical, nuvs and pathoscope shipped the same read
set under two different hashes for exactly this reason. The content hash gives
each fixture an identity that survives recompression.

**`provenance.upstream_verified`** distinguishes a claim that has been checked
from one that has not. All four subtractions are currently `false`: they are
Virtool exports from 2019-12-04, identified from their deflines but not yet
reproduced from their upstream sources. `prunus_persica.fa.gz` never will be —
two of its records were assembled inside Virtool and carry Virtool sequence
IDs, so it does not correspond to any single upstream download.

Recording an unverified claim as unverified is the point. A manifest that
asserted a TAIR URL nobody had checked would be worse than one that admits
what it does not know.
