# Console

The management UI of the Kosmoy Zig AI Gateway: a Next.js application that
talks to the control plane through a typed SDK generated from the control
plane's OpenAPI document. Users, providers, models, pricing, MCP servers,
virtual gateways, API keys and usage metrics are managed here.

## Run

The full stack (`make up` at the repository root) serves the console on
http://127.0.0.1:3000 with the default `administrator` account. For UI work,
start `make dev` at the repository root and run the console natively:

```sh
npm ci
npm run dev        # http://localhost:3000
```

`KOSMOY_API_ORIGIN` (default `http://127.0.0.1:8081`) is the control-plane
origin the server-side proxy under `src/app/api/v1/[...path]` forwards to.
Browser code only ever calls the console's own origin. The proxy
(`src/lib/server/control-plane-proxy.ts`, tested by `npm run test:proxy`)
keeps requests inside `/api/v1/`, forwards only the `Accept`,
`Accept-Language`, `Authorization` and `Content-Type` headers, refuses bodies
over 1 MiB with 413, bounds each exchange at 30 s, never relays cookies or the
control-plane origin, and answers 502
`{"detail": "control plane unavailable"}` (504 on timeout) when the control
plane cannot be reached.

## Codegen

`openapi/control-plane.json` is an exact snapshot exported from the control
plane. `src/lib/api/generated/` and `src/lib/api/limits.ts` are generated from
it and never hand-edited.

```sh
make openapi       # repository root: export, regenerate and check the registry
npm run gen:api    # regenerate from the committed snapshot only
```

## Checks

```sh
npm run check:generated   # generated code matches the snapshot
npm run check:registry    # docs/registry.json matches the snapshot
npm run test:registry
npm run test:pricing
npm run test:session
npm run test:proxy
npm run lint
npm run typecheck
npm run build
```

## Design

`docs/design-brief.md` is the design contract. `AGENTS.md` distills it into
operative rules and documents the screen and workflow conventions built on the
primitives under `src/components/ui/`.
