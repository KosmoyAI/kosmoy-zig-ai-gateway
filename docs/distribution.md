# Source and artifact licenses

The project's gateway, control plane, console and mock provider are Apache-2.0.
The root LICENSE and NOTICE apply to project source. Third-party code is not
relicensed by that declaration. Contributions use the DCO in CONTRIBUTING.md.

Docker builds use the **repository root** as context so all component artifacts
can carry the same project license and notice:

```sh
docker build -f gateway/Dockerfile -t kosmoy-gateway .
make build
```

| Artifact | License/notice locations |
| --- | --- |
| Gateway image | `/usr/share/licenses/kosmoy/`, `/usr/share/licenses/zig/LICENSE`; OS packages under `/usr/share/doc/` |
| Control plane image | `/app/LICENSE`, `/app/NOTICE`; Python distribution license files under `/opt/venv/`; OS packages under `/usr/share/doc/` |
| Console image | `/usr/share/licenses/kosmoy/`, `/usr/share/licenses/npm/` including package/version/repository inventory |
| Mock image | `/licenses/kosmoy/`, `/licenses/go/LICENSE` |
| PostgreSQL wrapper | `/usr/share/licenses/kosmoy/`; upstream PostgreSQL/Alpine retain their own license terms |

Next's standalone tracing does not reliably copy dependency license files. The
console build collects all dependency license/copyright/notice files before
tracing, retaining their relative paths and a `packages.json` inventory. This
includes build dependencies as well as runtime dependencies. It is an attribution
inventory, not a claim that every collected package executes in production.

Important third-party terms include Zig's MIT runtime, Go's BSD runtime, curl's
license, glibc's LGPL-2.1, caniuse-lite's CC-BY-4.0 and sharp/libvips's LGPL-3.0+
components. Keep the shared-library replacement mechanism, required notices and
corresponding-source obligations when redistributing modified or bundled artifacts.
Obtain the exact source matching the shipped package versions (including distro
patches); a generic upstream homepage is not a corresponding-source archive.

CI builds and tests local images but does not publish binaries or images. A
binary/image publisher must retain an SBOM, the matching source/license material
and the resolved image digest for that release. Source-only publication does not
claim those external redistribution steps have been completed.
