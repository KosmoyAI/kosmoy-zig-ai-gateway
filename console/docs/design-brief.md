# Kosmoy Zig AI Gateway — Design Brief

The interface is a production-grade control platform for an AI Gateway / LLM
infrastructure product. It must feel like the intersection of:

**Apple-level restraint and interaction craft × Linux engineering culture × a
beautiful terminal × modern infrastructure software.**

Result: minimal, extremely polished, technical, calm, fast, professional,
powerful, unmistakably built for engineers.

No generic SaaS dashboard. No cyberpunk. No flashy "AI" interface. No Apple
imitation — borrow Apple's discipline around hierarchy, typography, spatial
clarity, responsiveness, interaction physics, and reduction.

## 01 — Product character

High-performance, Linux-first AI gateway. Its architecture shapes its visual
character: `bounded, explicit, immutable, local, owned, fast, predictable,
observable`.

Routing: `client → virtual gateway → model → provider → upstream LLM`.

Concepts: GatewayShard, Runtime Generation, Virtual Gateway, Provider, Model
Route, Credential, Request, Streaming, Backpressure, Telemetry, Control Plane,
Data Plane, RBAC.

> This system is complicated underneath, but operating it feels obvious.

## 02 — Core aesthetic

True-black foundation:

```css
--background: #000000;
--surface-1: #050505;
--surface-2: #090909;
--surface-3: #0d0d0d;

--border-subtle: rgba(255,255,255,0.08);
--border-visible: rgba(255,255,255,0.14);

--text-primary: rgba(255,255,255,0.96);
--text-secondary: rgba(255,255,255,0.62);
--text-tertiary: rgba(255,255,255,0.38);
--text-disabled: rgba(255,255,255,0.22);
```

Black must feel deep and intentional, not a theme switch. Whitespace,
typography, alignment, subtle contrast create hierarchy. No large gray cards
everywhere. Prefer content on the black canvas; grouping via spacing. Surfaces
appear only where they communicate hierarchy or interaction.

## 03 — Color philosophy

Fundamentally monochrome: BLACK, WHITE, GRAY. White is the visual accent. No
purple/blue AI gradients. No neon-green hacker styling. Semantic colors only
for genuine system states (healthy, warning, error, disabled), sparingly —
status color occupies 2–5% of the interface. Understandable without color via
labels, icons, shape, typography, state text:

```
● healthy   ○ disabled   ! degraded   × failed
```

## 04 — Typography is the primary design material

Two voices. Primary UI: high-quality system sans (`system-ui`, SF Pro, Inter,
Geist) — clean, neutral, legible, restrained, excellent at small sizes.
Technical: monospace (Geist Mono, JetBrains Mono, IBM Plex Mono, SF Mono) used
selectively for IDs, model names, provider identifiers, routes, latencies,
timestamps, request IDs, HTTP status, tokens, API paths, keyboard shortcuts,
terminal commands, runtime info. Never the whole app in monospace. The tension
between proportional and precise monospace typography is the identity.

## 05 — Typography rules

- Large headings: 32–48px, 500–600, ~1.05 line-height, slightly negative tracking.
- Page title: 24–30px, 500–600, tight leading.
- Section title: 15–17px, 500–600.
- Body: 14–15px, 400–450, 1.45–1.6 line-height.
- UI labels: 12–13px, 500.
- Technical metadata: 11–13px monospace, 400–500, slightly positive tracking when tiny.
- Avoid excessive bold. A weighted 14px label can communicate more hierarchy than a giant heading.

## 06 — Density

High information density + generous structural spacing + precise typography =
calm technical interface. Larger spacing between conceptual groups, tighter
inside groups.

```
SYSTEM STATUS

Requests
12,842,331

p95 latency
184 ms
```

Don't put every metric in a separate card.

## 07 — Layout

Desktop primary. Persistent navigation:

```
┌───────────────┬─────────────────────────────────────┐
│ Kosmoy        │              workspace              │
│ overview      │                                     │
│ gateways      │                                     │
│ providers     │                                     │
│ models        │                                     │
│ requests      │                                     │
│ runtime       │                                     │
│ access        │                                     │
│ administrator │                                     │
└───────────────┴─────────────────────────────────────┘
```

Navigation narrow and extremely quiet. Typography and whitespace over icons;
icons support comprehension, never decorate.

## 08 — Navigation architecture

Overview · Gateways · Providers · Models · Requests · Runtime · Access
(Users/Groups/Roles). Exact domain terminology. Avoid vague
labels: Resources, Management, Tools, General. API and Settings are
intentionally absent from the navigation until they ship real views — no
placeholder sections.

## 09 — Overview screen

System console, not business dashboard. Runtime identity, generation, shards;
operational info: Requests, Throughput, Error rate, First-byte latency,
End-to-end latency, Tokens, Streaming requests, provider/model/gateway
distribution. Compact request-flow:

```
client ──▶ gateway ──▶ model ──▶ provider
```

ASCII should feel native and useful, never decorative.

## 10 — Terminal character

Secondary interaction language. Command palette (⌘K / Ctrl-K / /):
`gateway:new`, `runtime:reload`, `provider:add`, `request:inspect`,
`model:find llama`. Technical metadata:

```
req_8fc0a13
gateway/prod-eu
POST /v1/chat/completions
200
184ms
```

ASCII architecture diagrams, ASCII empty states (`$ no providers configured`),
tiny system banners (`gateway runtime · linux/amd64 · generation 184 · healthy`).

## 11 — Linux subculture

Subtle: precise monospace, shell-like command palette, man-page hierarchy,
keyboard-first, compact status output, explicit state, raw IDs, excellent
copy/paste. Playful easter eggs allowed in command search (`man gateway`,
`runtime --status`, `gateway ls`, `provider inspect`). Never: Matrix rain,
CRT effects, scanlines, fake boot, glitch animations, cyberpunk.

## 12 — Virtual Gateways

Scannable list:

```
NAME            STATUS    MODELS  CREDENTIALS  REQUESTS  UPDATED
production-eu   ● active  12      4            1.2m      4m ago
```

Selecting reveals Overview / Models / Credentials / Traffic / Permissions /
Configuration. Right-side inspector keeps context visible.

## 13 — Providers

Infrastructure resources, serious table/list, not colorful logo cards.
Secrets visually communicate redaction:

```
API KEY
••••••••••••••••••••••
redacted
```

## 14 — Models

Emphasize routing:

```
PUBLIC MODEL   PROVIDER          UPSTREAM
claude-sonnet  anthropic-primary claude-sonnet-4
```

## 15 — Request explorer

Dense, fast, keyboard-navigable table; inspector with request/routing/timing/
tokens/bytes/stream/outcome; restrained timing waterfall:

```
frame  ━
queue  ━
prepare  ━━
upstream  ━━━━━━━━━━━
first byte  ↑
downstream  ━━━━━
```

## 16 — Runtime screen

Like inspecting a Linux process: status, generation, shards, catalog
(published), last reload, `Reload runtime` action. No five confirmation
dialogs; reserve confirmation for genuinely meaningful consequences.

## 17 — Access control

Users, Groups, Roles, Permissions, Scoped assignments. Role detail:

```
Administrator
scope system
permissions users.* roles.* gateways.* providers.* models.* runtime.*
```

Gateway-scoped access must visually expose its scope (`Operator · scope
/gateway · production-eu`). Never mistake gateway scope for system scope.

## 18 — API experience

OpenAPI first-class. GET/POST tables of endpoints; request/headers/body/
response views. Heavy monospace. JSON viewers: spacing, copy controls, line
wrapping, restrained syntax colors, collapsible objects, clear error locations.

## 19 — Components

- Primary button: white bg, black text.
- Secondary: black bg, subtle white border, white text.
- Ghost: transparent, white/gray text.
- ~6–9px radius, not pills. Large floating surfaces slightly larger.
- Inputs are precision tools. Tables use extremely subtle separators.
- Cards don't automatically get shadows.

## 20 — Borders and surfaces

Hierarchy from spacing/alignment/typography/contrast first, borders second.
Divider: `rgba(255,255,255,.08)`. Prefer

```
heading
content
────────────────────────
```

over cards when cards add no semantic meaning.

## 21 — Motion

Physical, immediate, quiet. Respond on pointer-down; pressed buttons scale
0.98. Critically damped feel (damping ≈ 1.0, response 0.3–0.4s). No bounce for
menus/dialogs/tabs/nav. Animations start from current state, interruptible,
never block input, matching entry/exit paths (panel in from right → out right;
menus originate from trigger). Prefer transform + opacity. No arbitrary 500ms
fades. Fast before animated.

## 22 — Glass and translucency

Extremely careful. Possible: floating toolbar, command palette, popover,
context menu, modal, sticky inspector header.

```css
background: rgba(8,8,8,.82);
backdrop-filter: blur(20px);
border: 1px solid rgba(255,255,255,.10);
```

No glassmorphism. Most surfaces stay black and solid.

## 23 — Command palette

Exceptional. Navigation, creation, inspection, operational actions. Instant
keyboard navigation.

## 24 — Microcopy

Concise, technical: "Reload runtime", "Revoke credential", "Disable provider",
"Copy request ID", "View route". Confirmations state the consequence:

```
Revoke credential?

Requests using this credential will immediately fail authentication.

Cancel     Revoke
```

## 25 — Data visualization

Charts only when better than numbers/tables. Monochrome when possible.
Instrumentation-like: thin lines, minimal grid, no gradients, no giant
legends, no rainbow series. Tooltips expose precise values.

## 26 — Interaction philosophy

Always know: where am I? what state is the system in? what can I do? what will
this affect? how do I undo? Progressive disclosure — common path immediately,
advanced config one level deeper. Organize information correctly, don't hide it.

## 27 — Accessibility

Strong contrast; never rely on opacity so text is hard to read. Support
`prefers-reduced-motion`, `prefers-reduced-transparency`, `prefers-contrast`,
keyboard navigation, visible focus states, screen readers, large text. Reduced
motion → short cross-fades instead of spatial spring movement. Every
interactive target has a clear focus state.

## 28 — Responsive behavior

Desktop richest. Tablet preserves hierarchy. Small screens: collapse
navigation, preserve data hierarchy, dense tables → structured rows,
inspectors → full-screen sheets, actions reachable, never hide essential
operational state. Never just shrink the desktop UI.

## 29 — Aggressively avoid

Generic SaaS cards, blue/purple AI gradients, oversized heroes, glowing
borders, excessive pills, excessive rounding, rainbow charts, neon terminal
aesthetics, glass everywhere, fake terminal animations, decorative ASCII,
emoji-driven UI, unnecessary icons, giant metric cards, excessive shadows, 3D
illustrations, stock AI imagery, animated background grids, glowing orbs,
sci-fi visuals, arbitrary animations. If it doesn't improve understanding,
operation, navigation, feedback, or character — remove it.

## 30 — Design mantra

```
APPLE CRAFT        without Apple imitation.
TERMINAL CHARACTER without terminal cosplay.
LINUX CULTURE      without hacker clichés.
ADVANCED POWER     without dashboard clutter.
MINIMALISM         without removing necessary information.
BLACK              without becoming visually flat.
TYPOGRAPHY         as interface architecture.
```

Emotional target: **calm confidence**. Operating a highly engineered machine
through an interface of equal quality.

## 31 — First screen

Desktop Overview / Runtime Console with real-looking AI gateway data: identity,
runtime health, generation, throughput, latency, error rate, active gateways,
providers, models, recent requests, small routing visualization, command
palette affordance, system/runtime metadata. Then establish reusable patterns:
tables, inspectors, forms, command palette, status, metrics, request timeline,
modals, empty states, credentials, JSON/API viewers. Coherent product, not a
component demo.

## 32 — Final quality bar

Could an infrastructure engineer use this 8 hours a day? Does every spacing
value look intentional? Is typography excellent at 12px AND 40px? Can an expert
move quickly? Can a new user understand the architecture without docs? Distinct
without logos/branding? Terminal influence authentic, not decorative? Does every
animation communicate physics/hierarchy/state? Remove anything present merely
because dashboards normally contain it.

Final experience: **quiet from a distance and incredibly detailed up close.**
