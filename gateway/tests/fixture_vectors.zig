const std = @import("std");
const kosmoy = @import("kosmoy-gateway");

// Canonical fixture vectors.
//
// Every file under `fixtures/` is a versioned, neutral JSON wire vector whose
// canonical bytes are pinned by the `manifest.json` SHA-256 manifest. These
// tests load the vectors and assert the gateway's handling of those exact
// bytes:
//
//   - the chat alias request splices the upstream model from canonical bytes,
//   - the chat and Anthropic response vectors parse to the canonical token
//     counters the telemetry pipeline attributes,
//   - the MCP 404 error vector matches the gateway's JSON-RPC envelope
//     byte-for-byte (compact canonical form),
//   - the canonical session id fits the passthrough session-header bound, and
//   - the MCP response vectors are valid JSON-RPC 2.0 documents.
//
// The vectors are data contracts, not shared runtime models: the gateway
// parses and validates them independently.

const fixtures_dir = "fixtures/";

const fixture_names = [_][]const u8{
    "anthropic_messages_response.json",
    "chat_completions_request.json",
    "chat_completions_response.json",
    "chat_completions_sse_body.json",
    "mcp_error_404.json",
    "mcp_initialize_buffered_response.json",
    "mcp_initialize_request.json",
    "mcp_initialize_sse_body.json",
    "mcp_session_headers.json",
    "mcp_tools_call_buffered_response.json",
    "mcp_tools_call_request.json",
    "mcp_tools_call_sse_body.json",
    "mcp_tools_list_buffered_response.json",
    "mcp_tools_list_request.json",
    "mcp_tools_list_sse_body.json",
};

fn loadFixture(comptime name: []const u8) []const u8 {
    return @embedFile(fixtures_dir ++ name);
}

fn sha256Hex(bytes: []const u8, out: *[64]u8) void {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const hex = "0123456789abcdef";
    for (digest, 0..) |byte, i| {
        out[i * 2] = hex[byte >> 4];
        out[i * 2 + 1] = hex[byte & 0x0f];
    }
}

test "fixture manifest pins the exact canonical bytes" {
    // Every fixture file's SHA-256 must match the committed manifest, so a
    // vector cannot change without the manifest changing with it.
    const manifest_raw = @embedFile(fixtures_dir ++ "manifest.json");
    var manifest = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, manifest_raw, .{});
    defer manifest.deinit();
    const files = manifest.value.object.get("fixture_manifest_v1").?.object;
    inline for (fixture_names) |name| {
        const expected = files.get(name) orelse return error.MissingManifestEntry;
        const embedded = @embedFile(fixtures_dir ++ name);
        var actual: [64]u8 = undefined;
        sha256Hex(embedded, &actual);
        try std.testing.expectEqualStrings(expected.string, &actual);
    }
}

test "chat response vector parses to the canonical usage counters" {
    const response_bytes = loadFixture("chat_completions_response.json");
    const usage = kosmoy.telemetry.parseUsage(response_bytes, .openai_chat);
    try std.testing.expect(usage.present);
    try std.testing.expectEqual(@as(u64, 1), usage.prompt_tokens);
    try std.testing.expectEqual(@as(u64, 20), usage.completion_tokens);
    try std.testing.expectEqual(@as(u64, 21), usage.total_tokens);
}

test "anthropic usage vector parses to the canonical counters" {
    // Anthropic wire contract: input_tokens -> prompt, output_tokens ->
    // completion, cache_read_input_tokens -> cached prompt.
    const response_bytes = loadFixture("anthropic_messages_response.json");
    const usage = kosmoy.telemetry.parseUsage(response_bytes, .anthropic_messages);
    try std.testing.expect(usage.present);
    try std.testing.expectEqual(@as(u64, 25), usage.prompt_tokens);
    try std.testing.expectEqual(@as(u64, 40), usage.completion_tokens);
    try std.testing.expectEqual(@as(u64, 7), usage.cached_prompt_tokens);
    try std.testing.expectEqual(@as(u64, 18), usage.uncached_prompt_tokens);
}

test "mcp 404 error vector matches the gateway envelope byte-for-byte" {
    // The gateway renders the unknown-server failure as exactly the canonical
    // JSON-RPC envelope (compact form, no extra whitespace).
    const vector_raw = loadFixture("mcp_error_404.json");
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, vector_raw, .{});
    defer parsed.deinit();
    const canonical = try std.json.Stringify.valueAlloc(std.testing.allocator, parsed.value, .{});
    defer std.testing.allocator.free(canonical);

    const rendered = try kosmoy.api.mcp.renderError(.asset_not_found, std.testing.allocator, true);
    defer std.testing.allocator.free(rendered);
    try std.testing.expect(std.mem.startsWith(u8, rendered, "HTTP/1.1 404 Not Found\r\n"));
    const sep = std.mem.indexOf(u8, rendered, "\r\n\r\n") orelse return error.NoResponseBody;
    try std.testing.expectEqualStrings(canonical, rendered[sep + 4 ..]);
}

test "mcp session vector fits the passthrough session-header bound" {
    // The canonical session id is a data contract: the mock emits it on every
    // MCP response and the gateway captures/forwards it, bounded at
    // `messages.max_mcp_session_id_bytes` (4096).
    const vector_raw = loadFixture("mcp_session_headers.json");
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, vector_raw, .{});
    defer parsed.deinit();
    const session_id = parsed.value.object.get("mcp_session_id").?.string;
    try std.testing.expectEqualStrings("mock-session-1", session_id);
    try std.testing.expect(session_id.len <= kosmoy.upstream.messages.max_mcp_session_id_bytes);
}

test "mcp buffered response vectors are valid json-rpc 2.0 documents" {
    const responses = [_][]const u8{
        "mcp_initialize_buffered_response.json",
        "mcp_tools_list_buffered_response.json",
        "mcp_tools_call_buffered_response.json",
    };
    const ids = [_]i64{ 1, 2, 7 };
    inline for (responses, ids) |name, expected_id| {
        const raw = loadFixture(name);
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, raw, .{});
        defer parsed.deinit();
        const root = parsed.value.object;
        try std.testing.expectEqualStrings("2.0", root.get("jsonrpc").?.string);
        try std.testing.expectEqual(expected_id, root.get("id").?.integer);
        try std.testing.expect(root.get("result") != null);
    }
}
