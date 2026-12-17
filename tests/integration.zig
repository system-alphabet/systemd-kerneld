const std = @import("std");

const testing = std.testing;

fn exitCode(term: std.process.Child.Term) ?u8 {
    return switch (term) {
        .Exited => |code| code,
        else => null,
    };
}

fn runCli(
    a: std.mem.Allocator,
    cli: []const u8,
    env: *const std.process.EnvMap,
    extra: []const []const u8,
) !std.process.Child.RunResult {
    var argv: std.ArrayListUnmanaged([]const u8) = .{};
    try argv.append(a, cli);
    try argv.appendSlice(a, extra);
    return std.process.Child.run(.{
        .allocator = a,
        .argv = argv.items,
        .env_map = env,
        .max_output_bytes = 4 * 1024 * 1024,
    });
}

test "varlink round trip, CLI formatting and monitor stream" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // `zig build integration` installs both binaries before running this test.
    const daemon_exe = "./zig-out/bin/systemd-kerneld";
    const cli_exe = "./zig-out/bin/kernelctl";
    std.fs.cwd().access(daemon_exe, .{}) catch return error.SkipZigTest;
    std.fs.cwd().access(cli_exe, .{}) catch return error.SkipZigTest;

    const root = try std.fmt.allocPrint(a, "/tmp/systemd-kerneld-it-{d}", .{std.os.linux.getpid()});
    std.fs.cwd().deleteTree(root) catch {};
    const state_dir = try std.fs.path.join(a, &.{ root, "state" });
    try std.fs.cwd().makePath(state_dir);
    defer std.fs.cwd().deleteTree(root) catch {};

    const socket_path = try std.fs.path.join(a, &.{ root, "io.systemd.Kernel" });
    const config_path = try std.fs.path.join(a, &.{ root, "kerneld.conf" });
    try std.fs.cwd().writeFile(.{
        .sub_path = config_path,
        .data = "[Require]\nMinimumMicrocodeRevision=9223372036854775807\n",
    });

    var env = try std.process.getEnvMap(a);
    defer env.deinit();
    try env.put("KERNELD_SOCKET", socket_path);
    try env.put("SYSTEMD_KERNELD_CONFIG", config_path);

    var daemon = std.process.Child.init(&.{
        daemon_exe,
        "--socket",
        socket_path,
        "--state-dir",
        state_dir,
        "--interval",
        "60",
    }, a);
    daemon.stdin_behavior = .Ignore;
    daemon.stdout_behavior = .Ignore;
    daemon.stderr_behavior = .Ignore;
    daemon.env_map = &env;
    try daemon.spawn();
    var daemon_running = true;
    defer {
        if (daemon_running) {
            _ = daemon.kill() catch {};
        }
    }

    var ready = false;
    var attempt: usize = 0;
    while (attempt < 200) : (attempt += 1) {
        const ping = runCli(a, cli_exe, &env, &.{"ping"}) catch {
            std.time.sleep(50 * std.time.ns_per_ms);
            continue;
        };
        if (exitCode(ping.term) == 0) {
            try testing.expectEqualStrings("pong\n", ping.stdout);
            ready = true;
            break;
        }
        std.time.sleep(50 * std.time.ns_per_ms);
    }
    try testing.expect(ready);

    // status --json must be the raw varlink response.
    const json_status = try runCli(a, cli_exe, &env, &.{ "status", "--json" });
    try testing.expectEqual(@as(?u8, 0), exitCode(json_status.term));
    const parsed = try std.json.parseFromSlice(std.json.Value, a, json_status.stdout, .{});
    const params = parsed.value.object.get("parameters") orelse return error.InvalidResponse;
    const state = params.object.get("state") orelse return error.InvalidResponse;
    try testing.expect(state.object.get("reboot") != null);
    try testing.expect(state.object.get("health") != null);
    try testing.expect(params.object.get("errors") != null);
    const initial_violations = state.object.get("policy_violations") orelse return error.InvalidResponse;
    try testing.expect(initial_violations.array.items.len > 0);

    // --plain output is uncolored.
    const plain = try runCli(a, cli_exe, &env, &.{ "status", "--plain" });
    try testing.expectEqual(@as(?u8, 0), exitCode(plain.term));
    try testing.expect(std.mem.indexOf(u8, plain.stdout, "\x1b") == null);

    const history = try runCli(a, cli_exe, &env, &.{ "history", "--limit", "5" });
    try testing.expectEqual(@as(?u8, 0), exitCode(history.term));

    const kexec = try runCli(a, cli_exe, &env, &.{ "kexec", "--json" });
    try testing.expectEqual(@as(?u8, 0), exitCode(kexec.term));
    const kexec_parsed = try std.json.parseFromSlice(std.json.Value, a, kexec.stdout, .{});
    const kexec_params = kexec_parsed.value.object.get("parameters") orelse return error.InvalidResponse;
    const kexec_status = kexec_params.object.get("kexec") orelse return error.InvalidResponse;
    try testing.expect(kexec_status.object.get("kexec_loaded") != null);
    try testing.expect(kexec_status.object.get("crash_loaded") != null);
    try testing.expect(kexec_status.object.get("crash_size") != null);
    try testing.expect(kexec_params.object.get("errors") != null);

    const boot_history = try runCli(a, cli_exe, &env, &.{ "boot-history", "--json" });
    try testing.expectEqual(@as(?u8, 0), exitCode(boot_history.term));
    const boot_parsed = try std.json.parseFromSlice(std.json.Value, a, boot_history.stdout, .{});
    const boot_params = boot_parsed.value.object.get("parameters") orelse return error.InvalidResponse;
    try testing.expect(boot_params.object.get("records") != null);

    // Monitor streams event messages; --plain must not emit ANSI escapes.
    var monitor = std.process.Child.init(&.{ cli_exe, "monitor", "--plain" }, a);
    monitor.stdin_behavior = .Ignore;
    monitor.stdout_behavior = .Pipe;
    monitor.stderr_behavior = .Ignore;
    monitor.env_map = &env;
    try monitor.spawn();
    var monitor_running = true;
    defer {
        if (monitor_running) {
            _ = monitor.kill() catch {};
        }
    }

    var poll_fds = [_]std.posix.pollfd{.{
        .fd = monitor.stdout.?.handle,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    const readable = try std.posix.poll(&poll_fds, 5000);
    try testing.expect(readable > 0);
    var event_buf: [4096]u8 = undefined;
    const n = try monitor.stdout.?.read(&event_buf);
    try testing.expect(std.mem.indexOf(u8, event_buf[0..n], "\x1b") == null);

    _ = monitor.kill() catch {};
    monitor_running = false;

    // SIGHUP reloads kerneld.conf without stopping the daemon: removing the
    // policy requirement must clear policy_violations in the refreshed snapshot.
    try std.fs.cwd().writeFile(.{ .sub_path = config_path, .data = "" });
    try std.posix.kill(daemon.id, std.posix.SIG.HUP);
    var violations_after: usize = 1;
    attempt = 0;
    while (attempt < 100) : (attempt += 1) {
        const status_after = try runCli(a, cli_exe, &env, &.{ "status", "--json" });
        if (exitCode(status_after.term) == 0) {
            const after_parsed = try std.json.parseFromSlice(std.json.Value, a, status_after.stdout, .{});
            const after_params = after_parsed.value.object.get("parameters") orelse return error.InvalidResponse;
            const after_state = after_params.object.get("state") orelse return error.InvalidResponse;
            const after_violations = after_state.object.get("policy_violations") orelse return error.InvalidResponse;
            violations_after = after_violations.array.items.len;
            if (violations_after == 0) break;
        }
        std.time.sleep(50 * std.time.ns_per_ms);
    }
    try testing.expectEqual(@as(usize, 0), violations_after);

    const still_alive = try runCli(a, cli_exe, &env, &.{"ping"});
    try testing.expectEqual(@as(?u8, 0), exitCode(still_alive.term));

    _ = daemon.kill() catch {};
    daemon_running = false;
}
