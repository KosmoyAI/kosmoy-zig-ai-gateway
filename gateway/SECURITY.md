# Security

This is unsupported research code. We do not recommend deploying or relying on
it. No security-report responses or security fixes are provided; there are no
security-supported versions. See the repository-level [`SECURITY.md`](../SECURITY.md).

## Credentials

- Never commit provider keys, database passwords, private certificates or local
  environment files.
- Keep local values in `.env` or `.env.development`, both ignored by Git.
- Use `.env.example` only for names and non-secret defaults.
- Use parameterized seed scripts for credentials.
- Rotate a credential immediately if it appears in source, logs, benchmark
  output, review comments or Git history.

## Deployment

The compose stack at the repository root is development-only: PostgreSQL uses
trust authentication inside the compose network and published ports bind to
loopback. These defaults describe a local experiment, not a supported deployment.

## Implementation scope

The gateway validates upstream TLS certificates and authenticates data-plane
callers with snapshot-provisioned gateway credentials, but it does not terminate
downstream TLS. Administrator
authentication and authorization belong to the control plane.
