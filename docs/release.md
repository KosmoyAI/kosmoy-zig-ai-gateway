# Source-only R&D release

## Agreed scope

- Publish a fresh source snapshot under Apache-2.0. Keep the original repository,
  its Git history and its PR/issue discussions private. Retain source attribution,
  LICENSE, NOTICE and third-party notices in the snapshot.
- The copyright owner has confirmed publication rights. This documentation does
  not publish private legal records.
- The owner accepts the documented dependency exceptions and the shared-host
  benchmark evidence, with their stated limitations.
- Publish source only, with local-build instructions. Hosted binaries and images
  are outside this release; their additional obligations are in
  [distribution.md](distribution.md).
- This is unsupported research code. There are no security-supported versions,
  security-report responses or security fixes. Do not advertise an unmonitored
  reporting channel or a patch commitment.
- The owner reviews the preparation PR, merges it if approved, and performs the
  repository visibility change and announcement publication. Announcement text
  remains a draft until that review.

## Prepare a history-free candidate

From a clean checkout of the approved revision:

```sh
bash scripts/export-source.sh HEAD /path/outside/the/checkout
```

The exporter archives tracked files from the selected commit, with no `.git`
directory, old branches, tags, ignored credentials or GitHub discussion metadata.
It retains the benchmark bundle and emits an archive checksum. Review and scan
the extracted tree before publishing; an archive is not a secret scanner.

The public destination is `KosmoyAI/kosmoy-zig-ai-gateway`. Before reusing that
name, the owner must rename the existing private repository to an available
private archive name, record its new URL (including the preparation PR), and
update local remotes. Keep that repository private. Reusing its former name
means old links may resolve to the new repository rather than its private history.

Extract the reviewed archive into an empty directory, then create a new history:

```sh
git init -b main
git add .
git commit -s -m "Publish Apache-2.0 R&D source snapshot"
```

The owner creates the destination repository and pushes this new history. Do not
mirror-push the original repository. Enable Discussions in the new repository if
using the documented community links; settings do not transfer with source files.

## Evidence and final checks

- Verify archive and benchmark checksums. The benchmark's original source SHA is
  provenance from the private repository, not a public checkout target. Its
  `SOURCE_SHA256SUMS` verifies the benchmark implementation/build inputs against
  the fresh snapshot without publishing old Git history.
- `make check` and the source exporter validate the published comparison scope:
  Zig, LiteLLM, Bifrost and direct upstream only. Retain rejected comparison runs
  with their failure reasons; exclude them from successful timing tables.
- Scan the selected source and fresh repository, triage findings, and pass the
  component, contract and stack smoke checks on the new repository. A green job
  on the private repository does not configure CI in the new one.
- Check clone, CI badge, license and community links after creating the destination.
- Keep the per-shard throughput ceiling, lack of cross-shard rebalancing and
  preparation-worker handoff above 8 KiB explicit. Invite reproduction and
  challenges without claiming fastest performance or production readiness.

Draft copy is in [launch-draft.md](launch-draft.md). Every launch post ends with:

Kosmoy builds an AI governance platform for enterprises; this repository is an engineering experiment on one piece of it.
