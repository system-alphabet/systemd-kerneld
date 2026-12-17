const std = @import("std");
const yazap = @import("yazap");
const iface = @import("kernelInterface");
const client_mod = @import("client.zig");
const style = @import("lib").style;
const pager = @import("libpager");
const format = @import("format.zig");

const Allocator = std.mem.Allocator;

/// Original argv, used to re-run this binary through pkexec.
var process_args: []const []const u8 = &.{};

const Options = struct {
    json: bool = false,
    plain: bool = false,
    no_color: bool = false,
    no_pager: bool = false,
    ask_password: bool = true,
    socket: ?[]const u8 = null,
};

/// When true the next writeOut() bypasses the pager. Commands whose output
/// belongs to a child process or is a long-running stream set this.
var pager_disabled: bool = false;

const Ctx = struct {
    a: Allocator,
    options: Options,
    painter: style.Painter,
    socket: []const u8,
};

fn addCommon(command: *yazap.Command) !void {
    try command.addArgs(&.{
        yazap.Arg.booleanOption("json", null, "Print the raw varlink response JSON."),
        yazap.Arg.booleanOption("plain", null, "Disable color and emoji."),
        yazap.Arg.booleanOption("no-color", null, "Disable color."),
        yazap.Arg.booleanOption("no-pager", null, "Do not start a pager."),
        yazap.Arg.booleanOption("no-ask-password", null, "Never prompt for a polkit password."),
        yazap.Arg.singleValueOption("socket", null, "Varlink socket path."),
    });
}

fn readOptions(matches: yazap.ArgMatches) Options {
    return .{
        .json = matches.containsArg("json"),
        .plain = matches.containsArg("plain"),
        .no_color = matches.containsArg("no-color"),
        .no_pager = matches.containsArg("no-pager"),
        .ask_password = !matches.containsArg("no-ask-password"),
        .socket = matches.getSingleValue("socket"),
    };
}

/// Global options before the subcommand and options after it are both
/// accepted; later values win for the socket, booleans are ORed.
fn mergeOptions(global: Options, local: Options) Options {
    return .{
        .json = global.json or local.json,
        .plain = global.plain or local.plain,
        .no_color = global.no_color or local.no_color,
        .no_pager = global.no_pager or local.no_pager,
        .ask_password = global.ask_password and local.ask_password,
        .socket = local.socket orelse global.socket,
    };
}

fn socketPath(a: Allocator, override: ?[]const u8) ![]const u8 {
    if (override) |path| return a.dupe(u8, path);
    if (std.posix.getenv("KERNELD_SOCKET")) |path| return a.dupe(u8, path);

    const candidates = [_][]const u8{
        "/run/systemd/io.systemd.Kernel",
        "/run/systemd-kerneld/io.systemd.Kernel",
    };
    for (candidates) |candidate| {
        std.fs.cwd().access(candidate, .{}) catch continue;
        return a.dupe(u8, candidate);
    }
    if (std.posix.getenv("XDG_RUNTIME_DIR")) |dir| {
        return std.fs.path.join(a, &.{ dir, "systemd-kerneld", "io.systemd.Kernel" });
    }
    const uid = std.os.linux.getuid();
    return std.fmt.allocPrint(a, "/tmp/systemd-kerneld-{d}/io.systemd.Kernel", .{uid});
}

fn makeCtxFromOptions(a: Allocator, options: Options) !Ctx {
    pager_disabled = options.no_pager;
    return .{
        .a = a,
        .options = options,
        .painter = .{ .options = style.Options.detect(options.plain, options.no_color) },
        .socket = try socketPath(a, options.socket),
    };
}

fn makeCtx(a: Allocator, global: yazap.ArgMatches, local: ?yazap.ArgMatches) !Ctx {
    var options = readOptions(global);
    if (local) |matches| options = mergeOptions(options, readOptions(matches));
    return makeCtxFromOptions(a, options);
}

fn strerror(errno: std.os.linux.E) []const u8 {
    return switch (errno) {
        .ACCES => "Permission denied",
        .NOENT => "No such file or directory",
        .CONNREFUSED => "Connection refused",
        .AGAIN => "Resource temporarily unavailable",
        .INVAL => "Invalid argument",
        .NOTDIR => "Not a directory",
        .ISDIR => "Is a directory",
        .LOOP => "Too many levels of symbolic links",
        .NAMETOOLONG => "File name too long",
        .MFILE => "Too many open files",
        .NFILE => "Too many open files in system",
        .NOMEM => "Cannot allocate memory",
        .NOBUFS => "No buffer space available",
        .NETUNREACH => "Network is unreachable",
        .TIMEDOUT => "Connection timed out",
        .CONNRESET => "Connection reset by peer",
        .AFNOSUPPORT => "Address family not supported by protocol",
        .NOTSOCK => "Socket operation on non-socket",
        .PROTOTYPE => "Protocol wrong type for socket",
        .OPNOTSUPP => "Operation not supported",
        .ADDRINUSE => "Address already in use",
        else => @tagName(errno),
    };
}

/// Paint and print a diagnostic line on stderr. Fatal errors are red.
fn printError(ctx: Ctx, comptime fmt: []const u8, args: anytype) void {
    const message = std.fmt.allocPrint(ctx.a, fmt, args) catch return;
    const painted = ctx.painter.red(ctx.a, message) catch message;
    std.debug.print("{s}\n", .{painted});
}

fn fatal(ctx: Ctx, code: u8, comptime fmt: []const u8, args: anytype) noreturn {
    printError(ctx, fmt, args);
    std.process.exit(code);
}

fn openClient(ctx: Ctx) client_mod.Client {
    var errno: std.os.linux.E = .SUCCESS;
    return client_mod.Client.connect(ctx.socket, &errno) catch |err| switch (err) {
        error.AccessDenied => escalate(ctx),
        else => fatal(ctx, 1, "kernelctl: Cannot reach systemd-kerneld at {s}: errno {d} (E{s}): {s}.", .{
            ctx.socket,
            @intFromEnum(errno),
            @tagName(errno),
            strerror(errno),
        }),
    };
}

fn findExecutable(a: Allocator, name: []const u8) ?[]const u8 {
    const path_env = std.posix.getenv("PATH") orelse "/usr/local/bin:/usr/bin:/bin";
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const candidate = std.fs.path.join(a, &.{ dir, name }) catch continue;
        std.fs.cwd().access(candidate, .{}) catch continue;
        return candidate;
    }
    return null;
}

/// The daemon socket is only accessible to root (or to the daemon's own user).
/// When connecting is denied, re-run this same command through pkexec so
/// polkit can authenticate the administrator, mirroring how systemctl relies on
/// polkit for privileged operations.
fn escalate(ctx: Ctx) noreturn {
    if (std.os.linux.geteuid() == 0 or !ctx.options.ask_password) {
        fatal(ctx, 1, "kernelctl: Access denied.", .{});
    }

    const self_path = std.fs.selfExePathAlloc(ctx.a) catch {
        fatal(ctx, 1, "kernelctl: Access denied (cannot determine executable path).", .{});
    };
    const pkexec = findExecutable(ctx.a, "pkexec") orelse {
        fatal(ctx, 1, "kernelctl: Access denied (polkit's pkexec is not available).", .{});
    };
    // Forward the resolved socket through env(1), since pkexec sanitizes the
    // environment and a "--socket" argument may already be present.
    const env_path = findExecutable(ctx.a, "env") orelse "/usr/bin/env";
    const socket_env = std.fmt.allocPrint(ctx.a, "KERNELD_SOCKET={s}", .{ctx.socket}) catch {
        fatal(ctx, 1, "kernelctl: Access denied.", .{});
    };
    // pkexec may change the working directory, so carry it over for relative
    // paths.
    const cwd = std.process.getCwdAlloc(ctx.a) catch "";
    const cwd_env = std.fmt.allocPrint(ctx.a, "KERNELD_CWD={s}", .{cwd}) catch {
        fatal(ctx, 1, "kernelctl: Access denied.", .{});
    };

    var argv: std.ArrayListUnmanaged([]const u8) = .{};
    argv.appendSlice(ctx.a, &.{ pkexec, env_path, socket_env, cwd_env, self_path }) catch {
        fatal(ctx, 1, "kernelctl: Access denied.", .{});
    };
    if (process_args.len > 1) {
        for (process_args[1..]) |arg| {
            argv.append(ctx.a, arg) catch {
                fatal(ctx, 1, "kernelctl: Access denied.", .{});
            };
        }
    }

    const err = std.process.execv(ctx.a, argv.items);
    fatal(ctx, 1, "kernelctl: Authentication failed: {s}.", .{@errorName(err)});
}

fn writeOut(text: []const u8) void {
    pager.open(.{ .disable = pager_disabled });
    std.io.getStdOut().writeAll(text) catch {};
}

fn rawOut(ctx: Ctx, client: *client_mod.Client, method: []const u8, params: anytype) !void {
    const raw = client.callRaw(ctx.a, method, params, false) catch |err| {
        if (err == error.RemoteError) {
            fatal(ctx, 1, "kernelctl: {s}", .{client.errorMessage()});
        } else {
            fatal(ctx, 1, "kernelctl: Request failed: {s}.", .{@errorName(err)});
        }
    };
    writeOut(raw);
    writeOut("\n");
}

fn reportError(ctx: Ctx, client: *client_mod.Client, err: anyerror) void {
    if (err == error.RemoteError) {
        printError(ctx, "kernelctl: {s}", .{client.errorMessage()});
    } else if (err == error.DaemonUnavailable) {
        printError(ctx, "kernelctl: The daemon is unavailable.", .{});
    } else {
        printError(ctx, "kernelctl: Request failed: {s}.", .{@errorName(err)});
    }
}

fn runStatus(ctx: Ctx) !void {
    var client = openClient(ctx);
    defer client.deinit(ctx.a);

    if (ctx.options.json) {
        try rawOut(ctx, &client, "org.systemd.kerneld.GetState", .{});
        return;
    }

    const response = client.call(ctx.a, iface.GetState.ReturnType, "org.systemd.kerneld.GetState", .{}) catch |err| {
        reportError(ctx, &client, err);
        std.process.exit(1);
    };

    var last_boot: []const u8 = "No previous boot record.";
    var last_boot_level: []const u8 = "none";
    if (client.call(ctx.a, iface.GetBootHistory.ReturnType, "org.systemd.kerneld.GetBootHistory", .{})) |records| {
        for (records.records) |record| {
            if (std.mem.indexOf(u8, record, " kernel_crash ") != null) {
                last_boot = "Kernel crash.";
                last_boot_level = "crash";
                break;
            }
            if (std.mem.indexOf(u8, record, " reboot_completed ") != null) {
                if (std.mem.indexOf(u8, record, "normal shutdown") != null) {
                    last_boot = "Normal shutdown.";
                    last_boot_level = "normal";
                } else {
                    last_boot = "Unknown shutdown.";
                    last_boot_level = "unknown";
                }
                break;
            }
        }
    } else |_| {}

    const card = try format.statusCard(ctx.a, ctx.painter, response.state, response.errors, .{
        .last_boot = last_boot,
        .last_boot_level = last_boot_level,
    });
    writeOut(card);
}

fn runRunning(ctx: Ctx) !void {
    var client = openClient(ctx);
    defer client.deinit(ctx.a);
    if (ctx.options.json) {
        try rawOut(ctx, &client, "org.systemd.kerneld.GetRunning", .{});
        return;
    }
    const response = client.call(ctx.a, iface.GetRunning.ReturnType, "org.systemd.kerneld.GetRunning", .{}) catch |err| {
        reportError(ctx, &client, err);
        std.process.exit(1);
    };
    writeOut(try format.identityBlock(ctx.a, ctx.painter, style.Emoji.running, "Running kernel", response.running, "    "));
    for (response.errors) |detection_error| {
        const field = try ctx.painter.dim(ctx.a, detection_error.field);
        const reason = try ctx.painter.yellow(ctx.a, detection_error.reason);
        writeOut(try std.fmt.allocPrint(ctx.a, "    {s:<28} {s}\n", .{ field, reason }));
    }
}

fn runBoot(ctx: Ctx) !void {
    var client = openClient(ctx);
    defer client.deinit(ctx.a);
    if (ctx.options.json) {
        try rawOut(ctx, &client, "org.systemd.kerneld.GetBootTarget", .{});
        return;
    }
    const response = client.call(ctx.a, iface.GetBootTarget.ReturnType, "org.systemd.kerneld.GetBootTarget", .{}) catch |err| {
        reportError(ctx, &client, err);
        std.process.exit(1);
    };
    writeOut(try format.identityBlock(ctx.a, ctx.painter, style.Emoji.boot_target, "Boot target", response.boot_target, "    "));
    const source = try ctx.painter.dim(ctx.a, response.source);
    writeOut(try std.fmt.allocPrint(ctx.a, "    {s:<15} : {s}\n", .{ "Selection", source }));
}

fn runInstalled(ctx: Ctx) !void {
    var client = openClient(ctx);
    defer client.deinit(ctx.a);
    if (ctx.options.json) {
        try rawOut(ctx, &client, "org.systemd.kerneld.GetInstalled", .{});
        return;
    }
    const response = client.call(ctx.a, iface.GetInstalled.ReturnType, "org.systemd.kerneld.GetInstalled", .{}) catch |err| {
        reportError(ctx, &client, err);
        std.process.exit(1);
    };
    writeOut(try format.installedBlock(ctx.a, ctx.painter, response.installed));
}

fn runReboot(ctx: Ctx) !void {
    var client = openClient(ctx);
    defer client.deinit(ctx.a);
    if (ctx.options.json) {
        try rawOut(ctx, &client, "org.systemd.kerneld.GetRebootRequired", .{});
        return;
    }
    const response = client.call(ctx.a, iface.GetRebootRequired.ReturnType, "org.systemd.kerneld.GetRebootRequired", .{}) catch |err| {
        reportError(ctx, &client, err);
        std.process.exit(1);
    };
    writeOut(try format.rebootBlock(ctx.a, ctx.painter, response.reboot));
}

fn runHealth(ctx: Ctx) !void {
    var client = openClient(ctx);
    defer client.deinit(ctx.a);
    if (ctx.options.json) {
        try rawOut(ctx, &client, "org.systemd.kerneld.GetHealth", .{});
        return;
    }
    const response = client.call(ctx.a, iface.GetHealth.ReturnType, "org.systemd.kerneld.GetHealth", .{}) catch |err| {
        reportError(ctx, &client, err);
        std.process.exit(1);
    };
    writeOut(try format.healthBlock(ctx.a, ctx.painter, response.health));
}

fn runSecurity(ctx: Ctx) !void {
    var client = openClient(ctx);
    defer client.deinit(ctx.a);
    if (ctx.options.json) {
        try rawOut(ctx, &client, "org.systemd.kerneld.GetSecurity", .{});
        return;
    }
    const response = client.call(ctx.a, iface.GetSecurity.ReturnType, "org.systemd.kerneld.GetSecurity", .{}) catch |err| {
        reportError(ctx, &client, err);
        std.process.exit(1);
    };
    writeOut(try format.matrixBlock(ctx.a, ctx.painter, "Kernel security", response.security));
    for (response.errors) |detection_error| {
        const field = try ctx.painter.dim(ctx.a, detection_error.field);
        const reason = try ctx.painter.yellow(ctx.a, detection_error.reason);
        writeOut(try std.fmt.allocPrint(ctx.a, "  {s:<28} {s}\n", .{ field, reason }));
    }
}

fn runCapabilities(ctx: Ctx) !void {
    var client = openClient(ctx);
    defer client.deinit(ctx.a);
    if (ctx.options.json) {
        try rawOut(ctx, &client, "org.systemd.kerneld.GetCapabilities", .{});
        return;
    }
    const response = client.call(ctx.a, iface.GetCapabilities.ReturnType, "org.systemd.kerneld.GetCapabilities", .{}) catch |err| {
        reportError(ctx, &client, err);
        std.process.exit(1);
    };
    writeOut(try format.matrixBlock(ctx.a, ctx.painter, "Kernel capabilities", response.capabilities));
    for (response.errors) |detection_error| {
        const field = try ctx.painter.dim(ctx.a, detection_error.field);
        const reason = try ctx.painter.yellow(ctx.a, detection_error.reason);
        writeOut(try std.fmt.allocPrint(ctx.a, "  {s:<28} {s}\n", .{ field, reason }));
    }
}

fn runHistory(ctx: Ctx, matches: yazap.ArgMatches) !void {
    var client = openClient(ctx);
    defer client.deinit(ctx.a);
    var limit: ?i64 = null;
    if (matches.getSingleValue("limit")) |text| {
        limit = std.fmt.parseInt(i64, text, 10) catch {
            fatal(ctx, 1, "kernelctl: The --limit value must be an integer.", .{});
        };
    }
    if (ctx.options.json) {
        try rawOut(ctx, &client, "org.systemd.kerneld.GetHistory", .{ .limit = limit });
        return;
    }
    const response = client.call(ctx.a, iface.GetHistory.ReturnType, "org.systemd.kerneld.GetHistory", .{ .limit = limit }) catch |err| {
        reportError(ctx, &client, err);
        std.process.exit(1);
    };
    writeOut(try format.historyBlock(ctx.a, ctx.painter, response.events));
}

fn runBootHistory(ctx: Ctx) !void {
    var client = openClient(ctx);
    defer client.deinit(ctx.a);
    if (ctx.options.json) {
        try rawOut(ctx, &client, "org.systemd.kerneld.GetBootHistory", .{});
        return;
    }
    const response = client.call(ctx.a, iface.GetBootHistory.ReturnType, "org.systemd.kerneld.GetBootHistory", .{}) catch |err| {
        reportError(ctx, &client, err);
        std.process.exit(1);
    };
    writeOut(try format.bootHistoryBlock(ctx.a, ctx.painter, response.records));
}

fn runMonitor(ctx: Ctx) !void {
    pager_disabled = true;
    var reconnecting = false;
    while (true) {
        var errno: std.os.linux.E = .SUCCESS;
        var client = client_mod.Client.connect(ctx.socket, &errno) catch |err| {
            // A permission-denied socket goes through polkit like every other
            // subcommand instead of looping on the red notice below.
            if (err == error.AccessDenied) escalate(ctx);
            const line = try std.fmt.allocPrint(ctx.a, "Connection lost; reconnecting: errno {d} (E{s}): {s}.", .{
                @intFromEnum(errno),
                @tagName(errno),
                strerror(errno),
            });
            writeOut(try ctx.painter.red(ctx.a, line));
            writeOut("\n");
            std.time.sleep(1000 * std.time.ns_per_ms);
            reconnecting = true;
            continue;
        };
        if (reconnecting) {
            const notice = try ctx.painter.dim(ctx.a, "Reconnected.");
            writeOut(try std.fmt.allocPrint(ctx.a, "{s}\n", .{notice}));
        }
        reconnecting = false;
        client.beginMonitor(ctx.a) catch {
            client.deinit(ctx.a);
            std.time.sleep(1000 * std.time.ns_per_ms);
            reconnecting = true;
            continue;
        };

        while (true) {
            var event_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer event_arena.deinit();
            const event = client.nextEvent(event_arena.allocator()) catch break;
            const line = format.eventLine(event_arena.allocator(), ctx.painter, event) catch continue;
            writeOut(line);
            writeOut("\n");
        }
        client.deinit(ctx.a);

        // The stream broke without an errno of its own (a clean EOF has none);
        // the next connect attempt reports the failure with errno and strerror.
        std.time.sleep(1000 * std.time.ns_per_ms);
        reconnecting = true;
    }
}

fn runNotify(ctx: Ctx, matches: yazap.ArgMatches) !void {
    var client = openClient(ctx);
    defer client.deinit(ctx.a);

    var users: [1][]const u8 = undefined;
    var user_count: usize = 0;
    if (matches.getSingleValue("user")) |user| {
        users[0] = user;
        user_count = 1;
    }
    const force = matches.containsArg("force");

    if (ctx.options.json) {
        try rawOut(ctx, &client, "org.systemd.kerneld.NotifyUsers", .{
            .users = users[0..user_count],
            .message = if (force) @as(?[]const u8, "") else null,
        });
        return;
    }

    const response = client.call(ctx.a, iface.NotifyUsers.ReturnType, "org.systemd.kerneld.NotifyUsers", .{
        .users = users[0..user_count],
        .message = if (force) @as(?[]const u8, "") else null,
    }) catch |err| {
        reportError(ctx, &client, err);
        std.process.exit(1);
    };
    if (response.delivered > 0) {
        writeOut(try std.fmt.allocPrint(ctx.a, "Delivered {d} notification{s}.\n", .{
            response.delivered,
            if (response.delivered == 1) "" else "s",
        }));
    } else {
        const line = try ctx.painter.dim(ctx.a, "No notification was sent (already notified, disabled, or no logged-in users).");
        writeOut(try std.fmt.allocPrint(ctx.a, "{s}\n", .{line}));
    }
}

fn runKexec(ctx: Ctx) !void {
    var client = openClient(ctx);
    defer client.deinit(ctx.a);
    if (ctx.options.json) {
        try rawOut(ctx, &client, "org.systemd.kerneld.GetKexec", .{});
        return;
    }
    const response = client.call(ctx.a, iface.GetKexec.ReturnType, "org.systemd.kerneld.GetKexec", .{}) catch |err| {
        reportError(ctx, &client, err);
        std.process.exit(1);
    };
    writeOut(try format.kexecBlock(ctx.a, ctx.painter, response.kexec));
    for (response.errors) |detection_error| {
        const field = try ctx.painter.dim(ctx.a, detection_error.field);
        const reason = try ctx.painter.yellow(ctx.a, detection_error.reason);
        writeOut(try std.fmt.allocPrint(ctx.a, "  {s:<28} {s}\n", .{ field, reason }));
    }
}

fn runListModules(ctx: Ctx) !void {
    var client = openClient(ctx);
    defer client.deinit(ctx.a);
    if (ctx.options.json) {
        try rawOut(ctx, &client, "org.systemd.kerneld.ListModules", .{});
        return;
    }
    const response = client.call(ctx.a, iface.ListModules.ReturnType, "org.systemd.kerneld.ListModules", .{}) catch |err| {
        reportError(ctx, &client, err);
        std.process.exit(1);
    };
    writeOut(try format.modulesBlock(ctx.a, ctx.painter, response.modules));
    for (response.errors) |detection_error| {
        const field = try ctx.painter.dim(ctx.a, detection_error.field);
        const reason = try ctx.painter.yellow(ctx.a, detection_error.reason);
        writeOut(try std.fmt.allocPrint(ctx.a, "  {s:<28} {s}\n", .{ field, reason }));
    }
}

fn runListParams(ctx: Ctx) !void {
    var client = openClient(ctx);
    defer client.deinit(ctx.a);
    if (ctx.options.json) {
        try rawOut(ctx, &client, "org.systemd.kerneld.ListParams", .{});
        return;
    }
    const response = client.call(ctx.a, iface.ListParams.ReturnType, "org.systemd.kerneld.ListParams", .{}) catch |err| {
        reportError(ctx, &client, err);
        std.process.exit(1);
    };
    writeOut(try format.paramsBlock(ctx.a, ctx.painter, response.params));
    for (response.errors) |detection_error| {
        const field = try ctx.painter.dim(ctx.a, detection_error.field);
        const reason = try ctx.painter.yellow(ctx.a, detection_error.reason);
        writeOut(try std.fmt.allocPrint(ctx.a, "  {s:<28} {s}\n", .{ field, reason }));
    }
}

fn runListNamespaces(ctx: Ctx, matches: yazap.ArgMatches) !void {
    var filter_pid: ?i64 = null;
    if (matches.getSingleValue("pid")) |text| {
        filter_pid = std.fmt.parseInt(i64, text, 10) catch
            fatal(ctx, 2, "kernelctl: The --pid value must be an integer.", .{});
    }

    var filter_kinds: std.ArrayListUnmanaged([]const u8) = .{};
    if (matches.getMultiValues("kind")) |values| {
        for (values) |value| {
            var it = std.mem.splitScalar(u8, value, ',');
            while (it.next()) |piece| {
                const kind = std.mem.trim(u8, piece, " \t");
                if (kind.len > 0) try filter_kinds.append(ctx.a, kind);
            }
        }
    }
    const has_filters = filter_kinds.items.len > 0 or filter_pid != null;

    var client = openClient(ctx);
    defer client.deinit(ctx.a);
    if (ctx.options.json and !has_filters) {
        try rawOut(ctx, &client, "org.systemd.kerneld.ListNamespaces", .{});
        return;
    }
    const response = client.call(ctx.a, iface.ListNamespaces.ReturnType, "org.systemd.kerneld.ListNamespaces", .{}) catch |err| {
        reportError(ctx, &client, err);
        std.process.exit(1);
    };

    var filtered: std.ArrayListUnmanaged(iface.Namespace) = .{};
    for (response.namespaces) |ns| {
        if (filter_kinds.items.len > 0) {
            var matched = false;
            for (filter_kinds.items) |kind| {
                if (std.mem.eql(u8, kind, ns.kind)) {
                    matched = true;
                    break;
                }
            }
            if (!matched) continue;
        }
        if (filter_pid) |want_pid| {
            var matched = false;
            for (ns.processes) |pid| {
                if (pid == want_pid) {
                    matched = true;
                    break;
                }
            }
            if (!matched) continue;
        }
        try filtered.append(ctx.a, ns);
    }

    if (ctx.options.json) {
        const raw = try std.json.stringifyAlloc(ctx.a, .{
            .parameters = .{
                .namespaces = filtered.items,
                .errors = response.errors,
            },
        }, .{});
        writeOut(raw);
        writeOut("\n");
        return;
    }
    writeOut(try format.namespacesBlock(ctx.a, ctx.painter, filtered.items));
    for (response.errors) |detection_error| {
        const field = try ctx.painter.dim(ctx.a, detection_error.field);
        const reason = try ctx.painter.yellow(ctx.a, detection_error.reason);
        writeOut(try std.fmt.allocPrint(ctx.a, "  {s:<28} {s}\n", .{ field, reason }));
    }
}

fn runJoinNamespaces(ctx: Ctx, pid: i64, kinds: []const []const u8, command: []const []const u8) !void {
    pager_disabled = true;
    var client = openClient(ctx);
    defer client.deinit(ctx.a);
    const params = .{ .pid = pid, .kinds = kinds, .command = command };
    if (ctx.options.json) {
        try rawOut(ctx, &client, "org.systemd.kerneld.JoinNamespaces", params);
        return;
    }

    const response = client.call(ctx.a, iface.JoinNamespaces.ReturnType, "org.systemd.kerneld.JoinNamespaces", params) catch |err| {
        reportError(ctx, &client, err);
        std.process.exit(1);
    };
    if (response.stdout.len > 0) writeOut(response.stdout);
    if (response.stderr.len > 0) {
        std.io.getStdErr().writeAll(response.stderr) catch {};
    }
    if (response.exit_code != 0) {
        const code: u8 = if (response.exit_code > 0 and response.exit_code < 256)
            @intCast(response.exit_code)
        else
            1;
        std.process.exit(code);
    }
}

fn optionValue(arg: []const u8, long_name: []const u8, short_name: ?[]const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, arg, "--")) {
        if (std.mem.eql(u8, arg, long_name)) return "";
        if (arg.len > long_name.len + 1 and std.mem.startsWith(u8, arg, long_name) and arg[long_name.len] == '=') {
            return arg[long_name.len + 1 ..];
        }
    }
    if (short_name) |short| {
        if (std.mem.eql(u8, arg, short)) return "";
        if (arg.len > short.len + 1 and std.mem.startsWith(u8, arg, short) and arg[short.len] == '=') {
            return arg[short.len + 1 ..];
        }
    }
    return null;
}

/// `join-namespaces` needs to pass arbitrary command arguments through, which
/// yazap's option parser consumes. Handle this subcommand directly from argv.
fn handleJoinNamespaces(a: Allocator) !bool {
    var sub_index: ?usize = null;
    for (process_args, 0..) |arg, i| {
        if (i > 0 and std.mem.eql(u8, arg, "join-namespaces")) {
            sub_index = i;
            break;
        }
    }
    const si = sub_index orelse return false;
    for (process_args[1..], 1..) |arg, i| {
        if (i < si and (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h"))) return false;
    }

    var options: Options = .{};
    var pid: ?i64 = null;
    var kinds: std.ArrayListUnmanaged([]const u8) = .{};
    var command: std.ArrayListUnmanaged([]const u8) = .{};
    var after_separator = false;
    var bad_arg: ?[]const u8 = null;
    var bad_pid = false;

    var i: usize = 1;
    while (i < process_args.len) : (i += 1) {
        const arg = process_args[i];
        if (i == si) continue;
        if (after_separator) {
            try command.append(a, arg);
            continue;
        }
        if (i > si and std.mem.eql(u8, arg, "--")) {
            after_separator = true;
            continue;
        }
        if (i > si and (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h"))) return false;

        if (std.mem.eql(u8, arg, "--json")) {
            options.json = true;
        } else if (std.mem.eql(u8, arg, "--plain")) {
            options.plain = true;
        } else if (std.mem.eql(u8, arg, "--no-color")) {
            options.no_color = true;
        } else if (std.mem.eql(u8, arg, "--no-pager")) {
            options.no_pager = true;
        } else if (std.mem.eql(u8, arg, "--no-ask-password")) {
            options.ask_password = false;
        } else if (optionValue(arg, "--socket", null)) |value| {
            if (value.len == 0) {
                i += 1;
                options.socket = if (i < process_args.len) process_args[i] else null;
            } else {
                options.socket = value;
            }
        } else if (optionValue(arg, "--pid", "-p")) |value| {
            const text = if (value.len == 0) blk: {
                i += 1;
                break :blk if (i < process_args.len) process_args[i] else "";
            } else value;
            pid = std.fmt.parseInt(i64, text, 10) catch null;
            bad_pid = pid == null;
        } else if (optionValue(arg, "--kind", "-k")) |value| {
            const text = if (value.len == 0) blk: {
                i += 1;
                break :blk if (i < process_args.len) process_args[i] else "";
            } else value;
            try kinds.append(a, text);
        } else if (i > si and !std.mem.startsWith(u8, arg, "-")) {
            // Accept COMMAND without an explicit separator once options end.
            i -= 1;
            after_separator = true;
        } else if (i > si) {
            bad_arg = arg;
        }
    }

    const ctx = try makeCtxFromOptions(a, options);
    if (bad_pid) fatal(ctx, 2, "kernelctl: The --pid value must be an integer.", .{});
    const pid_value = pid orelse {
        if (bad_arg) |arg| fatal(ctx, 2, "kernelctl: Invalid option or value: {s}.", .{arg});
        fatal(ctx, 2, "kernelctl: join-namespaces requires --pid PID.", .{});
    };
    if (bad_arg) |arg| fatal(ctx, 2, "kernelctl: Invalid option or value: {s}.", .{arg});
    if (command.items.len == 0) {
        fatal(ctx, 2, "kernelctl: join-namespaces requires a command after --.", .{});
    }
    try runJoinNamespaces(ctx, pid_value, kinds.items, command.items);
    return true;
}

fn runPing(ctx: Ctx) !void {
    var client = openClient(ctx);
    defer client.deinit(ctx.a);
    if (ctx.options.json) {
        try rawOut(ctx, &client, "org.systemd.kerneld.Ping", .{});
        return;
    }
    _ = client_mod.Client.api.ping(&client, ctx.a) catch |err| {
        reportError(ctx, &client, err);
        std.process.exit(1);
    };
    writeOut("pong\n");
}

pub fn main() !void {
    defer pager.close();
    var gpa_state = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa_state.deinit();
    const gpa = gpa_state.allocator();

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    process_args = std.process.argsAlloc(a) catch &.{};

    // Restore the working directory of the unprivileged invocation after a
    // pkexec re-exec, so relative arguments still resolve.
    if (std.os.linux.geteuid() == 0) {
        if (std.posix.getenv("KERNELD_CWD")) |dir| std.posix.chdir(dir) catch {};
    }

    if (try handleJoinNamespaces(a)) return;

    var app = yazap.App.init(a, "kernelctl", "Query and control the kernel state daemon.");
    defer app.deinit();

    const root = app.rootCommand();
    try addCommon(root);

    inline for (.{
        .{ "status", "Show the kernel status summary." },
        .{ "running", "Show the running kernel identity." },
        .{ "boot", "Show the next boot target." },
        .{ "installed", "List installed kernel images." },
        .{ "reboot", "Show reboot-required details." },
        .{ "health", "Show kernel health." },
        .{ "security", "Show kernel security state." },
        .{ "capabilities", "Show the kernel capability matrix." },
        .{ "kexec", "Show kexec and kdump status." },
        .{ "boot-history", "Show boot, crash and fallback records." },
        .{ "monitor", "Stream kernel events." },
        .{ "list-modules", "List loaded kernel modules." },
        .{ "list-params", "List kernel and module parameters." },
        .{ "ping", "Check that the daemon is reachable." },
    }) |spec| {
        var command = app.createCommand(spec[0], spec[1]);
        try addCommon(&command);
        try root.addSubcommand(command);
    }

    {
        var command = app.createCommand("history", "Show recent kernel events.");
        try addCommon(&command);
        try command.addArg(yazap.Arg.singleValueOption("limit", null, "Maximum number of events."));
        try root.addSubcommand(command);
    }

    {
        var command = app.createCommand("list-namespaces", "List kernel namespaces and their processes.");
        try addCommon(&command);
        var kind_arg = yazap.Arg.multiValuesOption("kind", 'k', "Only show namespaces of this kind (default: all).", 16);
        kind_arg.setValuesDelimiter(",");
        try command.addArg(kind_arg);
        try command.addArg(yazap.Arg.singleValueOption("pid", 'p', "Only show namespaces shared by this process ID."));
        try root.addSubcommand(command);
    }

    {
        var command = app.createCommand("join-namespaces", "Run a command inside another process's namespaces.");
        try addCommon(&command);
        try command.addArg(yazap.Arg.singleValueOption("pid", 'p', "Target process ID."));
        var kind_arg = yazap.Arg.multiValuesOption("kind", 'k', "Namespace kind to join (default: all).", 16);
        kind_arg.setValuesDelimiter(",");
        try command.addArg(kind_arg);
        var command_arg = yazap.Arg.positional("COMMAND", "Command and arguments to run after --.", 1);
        command_arg.setProperty(.takes_multiple_values);
        try command.addArg(command_arg);
        try root.addSubcommand(command);
    }

    {
        var command = app.createCommand("notify", "Send a wall notification to logged-in users.");
        try addCommon(&command);
        try command.addArg(yazap.Arg.singleValueOption("user", 'u', "Only notify this user."));
        try command.addArg(yazap.Arg.booleanOption("force", null, "Send even if this update was already notified."));
        try root.addSubcommand(command);
    }

    const matches = app.parseProcess() catch {
        const painter: style.Painter = .{ .options = style.Options.detect(false, false) };
        fatal(.{ .a = a, .options = .{}, .painter = painter, .socket = "" }, 2, "kernelctl: Invalid arguments; run 'kernelctl --help' for usage.", .{});
    };

    if (matches.subcommandMatches("status")) |m| {
        try runStatus(try makeCtx(a, matches, m));
    } else if (matches.subcommandMatches("running")) |m| {
        try runRunning(try makeCtx(a, matches, m));
    } else if (matches.subcommandMatches("boot")) |m| {
        try runBoot(try makeCtx(a, matches, m));
    } else if (matches.subcommandMatches("installed")) |m| {
        try runInstalled(try makeCtx(a, matches, m));
    } else if (matches.subcommandMatches("reboot")) |m| {
        try runReboot(try makeCtx(a, matches, m));
    } else if (matches.subcommandMatches("health")) |m| {
        try runHealth(try makeCtx(a, matches, m));
    } else if (matches.subcommandMatches("security")) |m| {
        try runSecurity(try makeCtx(a, matches, m));
    } else if (matches.subcommandMatches("capabilities")) |m| {
        try runCapabilities(try makeCtx(a, matches, m));
    } else if (matches.subcommandMatches("kexec")) |m| {
        try runKexec(try makeCtx(a, matches, m));
    } else if (matches.subcommandMatches("history")) |m| {
        try runHistory(try makeCtx(a, matches, m), m);
    } else if (matches.subcommandMatches("boot-history")) |m| {
        try runBootHistory(try makeCtx(a, matches, m));
    } else if (matches.subcommandMatches("monitor")) |m| {
        try runMonitor(try makeCtx(a, matches, m));
    } else if (matches.subcommandMatches("notify")) |m| {
        try runNotify(try makeCtx(a, matches, m), m);
    } else if (matches.subcommandMatches("list-modules")) |m| {
        try runListModules(try makeCtx(a, matches, m));
    } else if (matches.subcommandMatches("list-params")) |m| {
        try runListParams(try makeCtx(a, matches, m));
    } else if (matches.subcommandMatches("list-namespaces")) |m| {
        try runListNamespaces(try makeCtx(a, matches, m), m);
    } else if (matches.subcommandMatches("ping")) |m| {
        try runPing(try makeCtx(a, matches, m));
    } else {
        // No subcommand: show the status card.
        try runStatus(try makeCtx(a, matches, null));
    }
}
