# Console Agent Guide

## Design System

`docs/design-brief.md` is the canonical design contract. Read it before
changing UI. The following rules distill it into operative constraints.

### Tokens

- All colors are CSS variables in `src/app/globals.css` (dark-only;
  `color-scheme: dark`) mapped into the Tailwind v4 `@theme`. Use the
  utilities — never raw hex/rgba in components or screens:
  - `bg-background`, `bg-surface-1|2|3`
  - `border-subtle`, `border-visible`
  - `text-primary`, `text-secondary`, `text-tertiary`, `text-disabled`
- The black/monochrome foundation is non-negotiable: no gradients, no neon,
  no decorative color. Semantic status color exists only for genuine system
  states (via the `Status` component) and stays 2–5% of any screen.
- The Kosmoy logo (`Brand`, `src/assets/`) keeps its official colours. It is
  the only brand colour in the UI; never recolour it or reuse its orange.

### Typography

- Two voices. Sans (`font-sans`, Geist) for UI; monospace (`font-mono`,
  Geist Mono) is reserved for technical metadata — IDs, model names, provider
  ids, routes, latencies, timestamps, request IDs, HTTP status, API paths,
  commands, terminal output. Never the whole app in monospace.
- Hierarchy from spacing/typography/contrast first, borders second.
  - Page title: 24–30px, 500–600, tight leading.
  - Section title: 15–17px, 500–600 (use `Section`).
  - Body: 14–15px, 400–450, 1.45–1.6 line-height.
  - UI labels: 12–13px, 500 (use `Field`).
  - Technical metadata: 11–13px mono.

### Components

- Screens compose primitives from `src/components/ui/`; **no inline styling
  in screens**. If a primitive is missing, extend the set — do not inline.
- `Button`: primary (white bg / black text), secondary (black bg + subtle
  border), ghost; ~7px radius; `active:scale-[0.98]`.
- `Switch`: accessible on/off (real `<button role="switch">`); white accent
  when on. Used for availability/activation states (model creation + config).
- `Status`: mono glyph + label — `● healthy  ○ disabled  ! degraded  ×
  failed`; color used sparingly, state readable without color.
- `SummaryPanel`: dense key/value inspector (mono values) for the sticky
  workbench summary; derives only from caller state, never fabricated.
- `StageSection`: numbered workbench stage header (`01 Title`) with dynamic
  `muted`/`important` emphasis (`required` tag) for complex config flows.
- `Table`: typed generic; subtle `border-subtle` separators; opt-in mono
  cells; row hover; keyboard-navigable rows when selectable.
- Icons only when they aid comprehension; default to typography.
- Grouping via spacing (`Section`) — cards only when they add meaning; cards
  never get automatic shadows.
- No pills; radii 6–9px.

### Motion

- No animation library. `transition` on color/opacity/transform only
  (~150ms); buttons `scale(0.98)` on `:active`.
- Respect `prefers-reduced-motion` (short cross-fades instead of movement,
  never spatial movement). No bounce, no decorative animation, no arbitrary
  500ms fades.

### Accessibility

- Strong contrast; never rely on opacity alone to convey text. Visible focus
  states everywhere (`:focus-visible`), full keyboard navigation, screen
  readers, large text.

### Data honesty

- Never fabricate gateway data. Anything the API does not return is a labeled
  placeholder or absent. Telemetry not exposed by the control API is rendered
  as a clearly-labeled mono `pending` placeholder — never invented numbers.

## Codegen Workflow

- `openapi/control-plane.json` is a committed snapshot exported from the Python
  FastAPI control plane with the backend's `scripts/export_openapi.py`.
- `src/lib/api/generated/` and `src/lib/api/limits.ts` are generated — never
  hand-edit either. Regenerate after refreshing the snapshot:
  `npm run gen:api` (`@hey-api/openapi-ts` + `scripts/gen-limits.mjs`, which
  derives the UI's input bounds from the spec's `maxLength`/`maxItems`).
- Provider taxonomy lives in `src/components/providers/providerMetadata.ts`,
  a UI-only registry typed `satisfies Record<ProviderKind, ...>` against the
  generated `ProviderRead["kind"]` union — a new provider kind fails
  TypeScript until the registry covers it. Components never duplicate the
  taxonomy or hardcode the numeric limits (`LIMITS` is the single UI source).
- The generated fetch SDK and TanStack Query options derive all
  request/response types from the FastAPI schema. Auth interceptors attach
  the Bearer access token and refresh on 401 exactly once per request. The
  control plane accepts each refresh token once, so refreshes are serialized
  across tabs with the Web Locks API (`src/lib/api/session-refresh.ts`,
  tested by `npm run test:session`): a tab re-reads storage inside the lock
  and adopts tokens another tab already renewed, and the session is cleared
  only when the refresh token still stored is rejected. Where Web Locks are
  unavailable (non-secure origins such as plain HTTP on a LAN address) the
  lock covers one tab only, and a tab whose refresh is rejected first waits
  up to 1 s for another tab to store the session it rotated. Tokens a
  refresh receives after the session was signed out or replaced are revoked,
  never stored; logout clears storage at once and revokes under the same
  lock. `AuthProvider` follows other tabs through the `storage` event.
- Tokens live in the browser (`localStorage`, key `kosmoy.auth`) — dev scope;
  a hardened build would use httpOnly cookies. Never call the authenticated
  client from server components; API calls happen in client components only.
- Pages render per request (`connection()` in the root layout) under a
  nonce-based Content-Security-Policy set by `src/proxy.ts`: scripts run only
  with the request's nonce (`'strict-dynamic'`), inline event handlers are
  blocked, and `connect-src 'self'` limits the browser to the console's own
  origin. `next.config.ts` adds `X-Frame-Options`, `X-Content-Type-Options`
  and `Referrer-Policy` everywhere and a `default-src 'none'` policy for the
  route handlers. Never add inline scripts or third-party origins.
- Access token lifetime is 900s (refresh-driven); the refresh token is opaque
  and returned exactly once.

## Management Screens

- Every entity with configuration has a full configure page: `/providers/[providerId]`
  (ProviderConfigPage), `/gateways/[gatewayId]` (a read-only Details overview
  + the `/edit` and `/api-keys` pages it links to), `/mcp/[name]`
  (McpConfigPage), and
  `/models/[modelId]` + `/models/[modelId]/pricing` (config + pricing). The
  model config page shares the creation workbench's visual language: numbered
  `StageSection` stages, a sticky `SummaryPanel` inspector, and remotes as
  numbered `RemoteUnit` routing units (provider/upstream fields, active
  checkbox, compact icon order/remove actions) in the same component
  (`src/components/models/RemoteUnit.tsx`) used by `/models/new`.
  List rows
  click through to these pages (`useRouter` push in `onRowClick`); the model
  name cell additionally links (a11y affordance).
- List tables pass `rowActions`/`rowActionsLabel` to `Table` (a trailing
  row-actions kebab) instead of writing hand-made action columns; the kebab
  toggle and its keydown never trigger the row click (the Table wrapper stops
  propagation). Enable/disable toggles live inside the kebab.
- Provider credentials are write-only: the control API never returns a key
  value — the provider DTO carries only a top-level `configured` boolean. The
  UI renders keys as `••••••••••••••••` and never shows real values.
- A gateway credential `api_key` is returned exactly once (credential
  creation response) on `/gateways/[gatewayId]/api-keys`. Show it in a mono
  block with
  `CopyButton`, keep it in local component state only, and never persist or
  re-show it.
- Every destructive action (delete provider/model/gateway, revoke credential)
  goes through `ConfirmDialog` with a concrete one-line consequence.
- Provider/model/gateway PATCH are TRUE partial updates: the client
  sends only what changed and an omitted provider api_key preserves the stored
  key. The provider edit form (reused on `/providers/[providerId]`, remounted
  via `key` after a successful save so its mount-only state re-prefills) sends
  `api_key: { mode: "replace", value }` only when the user enters a new key —
  enabling/disabling or renaming never requires re-entering it, and
  `redacted`/empty/null are never sent as preservation signals.
- The gateway edit page (`/gateways/[gatewayId]/edit`) sends a true-PATCH
  `GatewayUpdateInput`: the
  `name` is included only when it changed and the `assets` object always
  carries the current enabled model/MCP binding (explicit arrays replace the
  stored sets, so a name-only save preserves both bindings); MODEL BINDING and
  MCP BINDING both use the shared `DropdownMenu`
  primitive (an "add…" selection menu) with bound assets as removable tags.
  The dropdowns list only the enabled catalog/servers and visibly label
  bound-but-disabled assets as muted tags (excluded from the payload — the
  gateway cannot re-bind them). Credentials/API-key management lives on
  `/gateways/[gatewayId]/api-keys`, never on the edit page.
- MCP configure (`/mcp/[name]`) uses the generated single-resource GET, which
  accepts a UUID or name. The auth header is write-only: responses carry
  only a `{ kind, configured }` descriptor (shown honestly as "set"/"none"),
  and the form sends `credential: null` when untouched so an empty field
  cannot clear the stored value (`{ kind: "none" }` is what clears it).

## Navigation & Workflow

- The platform is route-guarded: `AuthGate` (mounted in `src/app/layout.tsx`
  inside `AuthProvider`) redirects unauthenticated sessions to `/login` and
  authenticated sessions away from `/login`. The sign-in form lives in
  `src/components/auth/LoginForm.tsx`; tokens stay in localStorage.
- Entity creation goes through the shared `CreateFlow` workflow
  (`src/components/ui/CreateFlow.tsx`) at `/providers/new`, `/models/new`,
  `/gateways/new` and `/mcp/new`. It has two variants: `simple` (default;
  single narrow column — providers, gateways, MCP) and `workbench`
  (`/models/new`; numbered conceptual stages, sticky breadcrumb/actions
  header, and a right-hand sticky `summary` derived purely from form state).
  Top-level `FieldSpec`s carry an optional `stage` object (reference identity
  groups consecutive fields); `repeatable` rows opt into a custom `renderRow`
  for model-domain remote units. List screens never host inline create forms;
  they link to the workflow route with a "+ Create X" button. `CreateFlow` is
  driven by `FieldSpec`s (text/password/select/checkbox/toggle/multiselect/
  conditional group) and a `submit` that returns
  `{ok:true}|{ok:false,error}`; on success `onDone` navigates back to the
  list, which refetches. `multiselect` fields (model/MCP assets on
  `/gateways/new`) render `DropdownMenu` + removable tags and store `string[]`
  in `CreateValues`.
- Icons come from the curated monochrome set in `src/components/ui/Icon.tsx`
  (stroke `currentColor`, tinted by the surrounding `text-*` utility). The
  sidebar and action buttons use icons only where they aid comprehension.
- The sidebar nav is Overview / Virtual Gateways / Providers / Models /
  Metrics / MCP (API and Settings are intentionally absent until they ship
  real views — no placeholder sections). Active-nav matching is prefix-based
  (exact only for the `/` Overview root), so detail/new pages
  (`/gateways/[id]`, `/providers/[id]`, `/models/[modelId]`, `/mcp/[name]`, all
  `/*/new`) highlight their parent section. The CommandPalette derives its
  navigation actions from the same `NAV` array automatically.
- `Metrics` (`/metrics`, `src/components/metrics/MetricsScreen.tsx`) consumes
  `GET /api/v1/usage/metrics` — window from/to + refresh, summary metrics, breakdowns
  by model/gateway/provider, and a paginated request table honoring
  `page.pages`. `MCP` (`/mcp`, `src/components/mcp/McpScreen.tsx`) consumes
  `GET/POST /api/v1/mcp-servers` and `PATCH/DELETE /api/v1/mcp-servers/{mcp_id}`.
  Neither screen ever fabricates data: what the API does not return is a
  labeled placeholder or absent.
- Never inline styling in screens; compose the primitives. Screens that add a
  new control or layout pattern should extend the `src/components/ui/` set.
