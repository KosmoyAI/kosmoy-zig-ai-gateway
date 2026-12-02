// `kosmoy-gateway-telemetry` module facade.
//
// Serving telemetry staging: per-request metric records (`records.zig` —
// `RequestMetrics`, `TelemetryAttribution`, usage parsing, process identity)
// and the bounded staging inbox plus drop/failure counters (`metrics.zig` —
// `MetricsEngine`). The facade root exposes the semantic capabilities directly
// (per ADR 0022): the record type, the staging engine and the process-identity
// contract. The `records`/`metrics` implementation namespaces are private;
// the only externally-reached symbols are promoted to the root. Serving-only:
// persistence is delivered by the bounded HTTP usage publisher.
const std = @import("std");

const records = @import("records.zig");
const metrics = @import("metrics.zig");

// Per-request record surface (`records.zig`).
pub const RequestMetrics = records.RequestMetrics;
pub const TelemetryAttribution = records.TelemetryAttribution;
pub const Outcome = records.Outcome;
pub const TokenUsage = records.TokenUsage;
pub const initProcessIdentity = records.initProcessIdentity;
pub const processInstanceId = records.processInstanceId;
pub const parseUsage = records.parseUsage;
pub const captureRawUsage = records.captureRawUsage;
pub const max_raw_usage_bytes = records.max_raw_usage_bytes;
pub const providerReported = records.providerReported;
pub const UsageSseAccumulator = records.UsageSseAccumulator;
pub const max_usage_sse_record_bytes = records.max_usage_sse_record_bytes;
pub const requestedAtMs = records.requestedAtMs;

// Staging engine surface (`metrics.zig`).
pub const MetricsEngine = metrics.MetricsEngine;
pub const flush_idle_kick_ns = metrics.flush_idle_kick_ns;

test {
    _ = @import("records.zig");
    _ = @import("metrics.zig");
}
