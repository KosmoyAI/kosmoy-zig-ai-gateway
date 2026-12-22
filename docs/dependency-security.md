# Dependency review

Keep runtime and development-tool findings separate when reviewing dependency
scanners; neither a severity count nor a clean scan proves exploitability or
absence of vulnerabilities. Run `npm audit --omit=dev` in `console/` and scan
the Python lockfile and final images before publishing a release.

The console uses pinned Next/React versions and targeted overrides for sharp,
source-map-js, js-yaml, cross-spawn and semver. Docker base and comparison images are digest-pinned;
OS package installation still resolves current distribution repositories, so
record the final built image IDs rather than claiming bit-for-bit rebuilds.

## Development-tool exception

`braces` has an unresolved stack-exhaustion advisory
[GHSA-vfj7-8cjw-p6xm](https://github.com/advisories/GHSA-vfj7-8cjw-p6xm), propagated
through micromatch/fast-glob and the Next ESLint plugin/configuration. It is a
development dependency used by lint tooling, not a production console request
handler. The scanner has no patched version in the current dependency chain.
Keep lint configuration and glob patterns under maintainer control, review PRs
that modify them, and update when the dependency chain has a supported fix.
Do not downgrade the runtime framework just to remove a development advisory.

This exception does not suppress scanner output and does not cover new findings.

## Base-image findings

The gateway and control-plane images use Debian 13 and apply available OS
updates. They still have Debian advisories without a fixed package version in
the scanner database; this is not a zero-vulnerability image claim. The console
runtime removes unused npm/yarn and the control plane removes unused pip.

The PostgreSQL image layers available Alpine updates over the pinned official
image, retaining its entrypoint and data layout. Its bundled `gosu` privilege
dropper still triggers old Go-library advisories: it is a local startup utility,
not a Go TLS/HTTP server. Those package detections are retained in scanner output;
they are not PostgreSQL TLS vulnerabilities. Review the helper's local-user/group
database parsing separately if modifying image accounts.

Review the original advisory and actual feature use before deployment:

- util-linux mount/nsenter advisories require local privileged mount/namespace
  operations; normal services run as unprivileged users and do not perform these.
- The systemd-homed advisory does not describe the libsystemd logging client;
  these containers do not run a homed service. ncurses/Perl/libacl reports concern
  tools or privileged file operations outside the normal request path.
- libcurl advisories cover schemeless SFTP/SCP command-line host verification,
  STARTTLS, Negotiate service reuse, and Digest proxy-authentication reuse.
  The documented workload uses HTTP(S) with bearer credentials. Custom proxy
  environments need separate review: the gateway honors libcurl proxy variables,
  so do not treat all curl findings as unreachable in every deployment.

Digest pinning preserves the reviewed base identity; it also requires deliberate
updates when fixes become available. Re-scan the built artifact and keep the full
SBOM/report privately or with the release's distribution material.
