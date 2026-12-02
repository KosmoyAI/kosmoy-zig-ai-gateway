# Provider Usage Pricing Frontend Contract

The reusable audit display and exact-decimal helpers are contract-independent.
Final screen wiring must wait for regenerated artifacts and must adapt generated
DTOs at the screen boundary rather than importing generated types into the UI
primitives.

## Required Generated Contract

- A model-remote identifier and read model exposing provider kind, API surface,
  usage dialect, and versioned calculator ID.
- A generated discriminated union for pricing policy configuration. Each union
  member must have a stable calculator discriminator and exactly the required
  decimal rate fields for that calculator, including currency and rate unit.
- Policy list/create operations scoped to a model remote, with absolute
  `valid_from` and nullable `valid_to`, calculator identity, typed configuration,
  and current/history results.
- Generated constraints for every pricing field, interval, and collection.
- A usage-event detail operation keyed by request/event identity.
- Usage detail fields for provider kind, API surface, usage dialect, usage
  status, calculator identity/version, calculation status, provider-reported
  total/cost/currency, calculated cost/currency, raw usage, dimensions, and
  charge lines.
- Dimension fields: stable ID or ordinal, namespace, metric/dimension, unit,
  exact quantity, source path, and attributes.
- Charge-line fields: stable ID or ordinal, dimension, exact quantity, unit,
  exact rate, exact amount, currency, calculator version, and source dimension.
- The metrics request row must expose the stable identifier needed to navigate
  to usage detail. Route shape should be chosen only after that identifier and
  generated detail operation exist.

## Wiring Rules

- Switch exhaustively on the generated calculator discriminator. A new member
  must fail TypeScript until its form adapter is implemented.
- Keep decimal values as strings through form state, payload construction, and
  audit rendering. Do not convert billing values through JavaScript `number`.
- Show absent, null, and zero distinctly. Raw usage must be rendered without
  normalization or inferred fields.
- Use only generated query/mutation options and generated limits. Do not add
  endpoint strings, clients, or generic request hooks.
