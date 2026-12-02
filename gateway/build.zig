const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const http_mod = module(b, "src/http/root.zig", target, optimize);
    const provider_mod = module(b, "src/provider/root.zig", target, optimize);
    const catalog_mod = module(b, "src/catalog.zig", target, optimize);
    catalog_mod.addImport("kosmoy-gateway-provider", provider_mod);

    const platform_mod = module(b, "src/platform/root.zig", target, optimize);
    const time_mod = module(b, "src/time/iso8601.zig", target, optimize);
    const debug_mod = module(b, "src/debug/root.zig", target, optimize);

    const runtime_state_mod = module(b, "src/runtime_state/root.zig", target, optimize);
    runtime_state_mod.addImport("kosmoy-gateway-catalog", catalog_mod);

    const telemetry_mod = module(b, "src/telemetry/root.zig", target, optimize);
    telemetry_mod.addImport("kosmoy-gateway-runtime-state", runtime_state_mod);
    telemetry_mod.addImport("kosmoy-gateway-catalog", catalog_mod);
    telemetry_mod.addImport("kosmoy-gateway-http", http_mod);
    telemetry_mod.addImport("kosmoy-gateway-platform", platform_mod);

    const security_mod = module(b, "src/security/root.zig", target, optimize);
    security_mod.addImport("kosmoy-gateway-http", http_mod);
    security_mod.addImport("kosmoy-gateway-runtime-state", runtime_state_mod);

    const upstream_mod = module(b, "src/upstream/root.zig", target, optimize);
    upstream_mod.addImport("kosmoy-gateway-http", http_mod);
    upstream_mod.addImport("kosmoy-gateway-catalog", catalog_mod);
    upstream_mod.addImport("kosmoy-gateway-runtime-state", runtime_state_mod);
    upstream_mod.addImport("kosmoy-gateway-telemetry", telemetry_mod);
    upstream_mod.addImport("kosmoy-gateway-platform", platform_mod);
    upstream_mod.addImport("kosmoy-gateway-debug", debug_mod);
    addCurl(b, upstream_mod);

    const forwarding_mod = module(b, "src/forwarding/root.zig", target, optimize);
    forwarding_mod.addImport("kosmoy-gateway-http", http_mod);
    forwarding_mod.addImport("kosmoy-gateway-catalog", catalog_mod);
    forwarding_mod.addImport("kosmoy-gateway-runtime-state", runtime_state_mod);
    forwarding_mod.addImport("kosmoy-gateway-telemetry", telemetry_mod);
    forwarding_mod.addImport("kosmoy-gateway-upstream", upstream_mod);
    forwarding_mod.addImport("kosmoy-gateway-platform", platform_mod);

    const api_mod = module(b, "src/api/root.zig", target, optimize);
    api_mod.addImport("kosmoy-gateway-http", http_mod);
    api_mod.addImport("kosmoy-gateway-catalog", catalog_mod);
    api_mod.addImport("kosmoy-gateway-runtime-state", runtime_state_mod);
    api_mod.addImport("kosmoy-gateway-upstream", upstream_mod);
    api_mod.addImport("kosmoy-gateway-forwarding", forwarding_mod);
    api_mod.addImport("kosmoy-gateway-debug", debug_mod);

    const scheduler_mod = module(b, "src/scheduler/root.zig", target, optimize);
    scheduler_mod.addImport("kosmoy-gateway-platform", platform_mod);
    scheduler_mod.addImport("kosmoy-gateway-upstream", upstream_mod);
    scheduler_mod.addImport("kosmoy-gateway-forwarding", forwarding_mod);
    scheduler_mod.addImport("kosmoy-gateway-runtime-state", runtime_state_mod);
    scheduler_mod.addImport("kosmoy-gateway-telemetry", telemetry_mod);

    const net_mod = module(b, "src/net/root.zig", target, optimize);
    net_mod.addImport("kosmoy-gateway-platform", platform_mod);
    net_mod.addImport("kosmoy-gateway-runtime-state", runtime_state_mod);
    net_mod.addImport("kosmoy-gateway-telemetry", telemetry_mod);
    net_mod.addImport("kosmoy-gateway-upstream", upstream_mod);
    net_mod.addImport("kosmoy-gateway-scheduler", scheduler_mod);
    net_mod.addImport("kosmoy-gateway-security", security_mod);
    net_mod.addImport("kosmoy-gateway-http", http_mod);
    net_mod.addImport("kosmoy-gateway-forwarding", forwarding_mod);
    net_mod.addImport("kosmoy-gateway-api", api_mod);

    const runtime_remote_mod = module(b, "src/runtime_remote/root.zig", target, optimize);
    runtime_remote_mod.addImport("kosmoy-gateway-catalog", catalog_mod);
    runtime_remote_mod.addImport("kosmoy-gateway-provider", provider_mod);
    runtime_remote_mod.addImport("kosmoy-gateway-runtime-state", runtime_state_mod);
    runtime_remote_mod.addImport("kosmoy-gateway-platform", platform_mod);
    addCurl(b, runtime_remote_mod);

    const telemetry_http_mod = module(b, "src/telemetry_http/root.zig", target, optimize);
    telemetry_http_mod.addImport("kosmoy-gateway-telemetry", telemetry_mod);
    telemetry_http_mod.addImport("kosmoy-gateway-platform", platform_mod);
    telemetry_http_mod.addImport("kosmoy-gateway-time", time_mod);
    addCurl(b, telemetry_http_mod);

    const lib_mod = module(b, "src/root.zig", target, optimize);
    lib_mod.addImport("kosmoy-gateway-http", http_mod);
    lib_mod.addImport("kosmoy-gateway-api", api_mod);
    lib_mod.addImport("kosmoy-gateway-provider", provider_mod);
    lib_mod.addImport("kosmoy-gateway-catalog", catalog_mod);
    lib_mod.addImport("kosmoy-gateway-runtime-state", runtime_state_mod);
    lib_mod.addImport("kosmoy-gateway-runtime-remote", runtime_remote_mod);
    lib_mod.addImport("kosmoy-gateway-telemetry", telemetry_mod);
    lib_mod.addImport("kosmoy-gateway-telemetry-http", telemetry_http_mod);
    lib_mod.addImport("kosmoy-gateway-platform", platform_mod);
    lib_mod.addImport("kosmoy-gateway-time", time_mod);
    lib_mod.addImport("kosmoy-gateway-debug", debug_mod);
    lib_mod.addImport("kosmoy-gateway-security", security_mod);
    lib_mod.addImport("kosmoy-gateway-upstream", upstream_mod);
    lib_mod.addImport("kosmoy-gateway-forwarding", forwarding_mod);
    lib_mod.addImport("kosmoy-gateway-scheduler", scheduler_mod);
    lib_mod.addImport("kosmoy-gateway-net", net_mod);

    const exe_mod = module(b, "src/main.zig", target, optimize);
    exe_mod.addImport("kosmoy-gateway", lib_mod);

    const tests_mod = module(b, "tests/all.zig", target, optimize);
    tests_mod.addImport("kosmoy-gateway", lib_mod);
    // Regression tests that must wait out tens of seconds of wall-clock time
    // skip unless `-Dslow-tests` is passed. CI passes it.
    const test_options = b.addOptions();
    test_options.addOption(bool, "slow_tests", b.option(bool, "slow-tests", "Also run the slow wall-clock regression tests (CI enables them)") orelse false);
    tests_mod.addOptions("test_options", test_options);

    const internal_tests_mod = module(b, "src/internal_tests.zig", target, optimize);
    internal_tests_mod.addImport("kosmoy-gateway-http", http_mod);
    internal_tests_mod.addImport("kosmoy-gateway-api", api_mod);
    internal_tests_mod.addImport("kosmoy-gateway-catalog", catalog_mod);
    internal_tests_mod.addImport("kosmoy-gateway-runtime-state", runtime_state_mod);
    internal_tests_mod.addImport("kosmoy-gateway-telemetry", telemetry_mod);
    internal_tests_mod.addImport("kosmoy-gateway-platform", platform_mod);
    internal_tests_mod.addImport("kosmoy-gateway-debug", debug_mod);
    internal_tests_mod.addImport("kosmoy-gateway-security", security_mod);
    internal_tests_mod.addImport("kosmoy-gateway-upstream", upstream_mod);
    internal_tests_mod.addImport("kosmoy-gateway-forwarding", forwarding_mod);
    internal_tests_mod.addImport("kosmoy-gateway-scheduler", scheduler_mod);
    internal_tests_mod.addImport("kosmoy-gateway-net", net_mod);
    addCurl(b, internal_tests_mod);

    const lib = b.addLibrary(.{ .linkage = .static, .name = "kosmoy-gateway", .root_module = lib_mod });
    b.installArtifact(lib);
    const exe = b.addExecutable(.{ .name = "kosmoy-gateway", .root_module = exe_mod });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    b.step("run", "Run the app").dependOn(&run_cmd.step);

    const test_step = b.step("test", "Run unit tests");
    const test_modules = [_]*std.Build.Module{
        lib_mod,        exe_mod,       tests_mod,         internal_tests_mod, http_mod,      api_mod,
        provider_mod,   catalog_mod,   runtime_state_mod, runtime_remote_mod, telemetry_mod, telemetry_http_mod,
        net_mod,        platform_mod,  time_mod,          debug_mod,          security_mod,  upstream_mod,
        forwarding_mod, scheduler_mod,
    };
    for (test_modules) |test_mod| {
        const run_test = b.addRunArtifact(b.addTest(.{ .root_module = test_mod }));
        test_step.dependOn(&run_test.step);
    }
}

fn module(b: *std.Build, path: []const u8, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    return b.createModule(.{ .root_source_file = b.path(path), .target = target, .optimize = optimize });
}

fn addCurl(b: *std.Build, target: *std.Build.Module) void {
    target.link_libc = true;
    target.linkSystemLibrary("curl", .{});
    if (b.graph.environ_map.get("CURL_INCLUDE_DIR")) |path| target.addIncludePath(.{ .cwd_relative = path });
    if (b.graph.environ_map.get("CURL_LIB_DIR")) |path| {
        target.addLibraryPath(.{ .cwd_relative = path });
        target.addRPath(.{ .cwd_relative = path });
    }
}
