# Source distribution and benchmark provenance

Kosmoy Zig AI Gateway is distributed as source under [Apache 2.0](../LICENSE).
The [gateway](../gateway/), [control plane](../control-plane/),
[console](../console/) and [mock provider](../mock-provider/) are included.
Build the images locally from the repository root. The project does not
publish prebuilt images or binaries.

[Run the local experiment](../README.md#quick-start) ·
[Build the stack](local-stack.md) · [License notices](distribution.md) ·
[Security policy](../SECURITY.md)

## Which revision did the benchmark use?

The benchmark JSON records the development revision used for each run.
Those identifiers predate the public source snapshot. Use the files in the
published bundles to verify what was measured.

| Bundle | Contents |
| --- | --- |
| [October 26, 2026](../gateway/bench/published/2026-10-26-rust/README.md) | Two accepted buffered profiles with five targets, the Rust metadata exception and a rejected four-target streaming attempt |
| [October 14, 2026](../gateway/bench/published/2026-10-14-comparisons/README.md) | Three accepted four-target profiles, a rejected higher-concurrency attempt and the original harness files that later changed |

`SOURCE_SHA256SUMS` identifies measured inputs relative to the repository
root. `SHA256SUMS` covers the files in each bundle. Both bundles retain
superseded inputs in `measured-inputs/`, including the dependency files of the
measured builds. Files ending in `.measured` have an added suffix so that
dependency scanners skip them; remove it to rebuild. The manifests do not guarantee
bit-for-bit reproduction of container images, or the same performance on a
different host.

## Verify the evidence

From a clean Git checkout, with Python 3 and GNU coreutils, run the following.

```sh
python3 scripts/check-public-evidence.py
python3 scripts/benchmark_readme.py --check
for bundle in gateway/bench/published/2026-10-*; do
  sha256sum --check "$bundle/SOURCE_SHA256SUMS" || exit 1
  (cd "$bundle" && sha256sum --check SHA256SUMS) || exit 1
done
```

The checks verify the benchmark tables, measured inputs, pass counts, and
the separation of valid and rejected runs. They do not execute the gateway.
See [how to run a fresh comparison](benchmark.md).

## Export a source archive

```sh
out="$(mktemp -d)"
bash scripts/export-source.sh HEAD "$out"
(cd "$out" && sha256sum --check *.sha256)
```

The exporter packages the specified commit using `git archive`. It includes
tracked files such as [LICENSE](../LICENSE) and [NOTICE](../NOTICE). Review
the contents before sharing. A checksum can detect changes to an archive,
but it cannot tell you whether the files belong in it.
