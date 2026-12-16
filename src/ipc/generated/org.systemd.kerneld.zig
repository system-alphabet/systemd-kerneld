const std = @import("std");
const interface = @This();
pub const name = "org.systemd.kerneld";
pub const description =
    \\# Kernel State and Lifecycle service.
    \\# Read-heavy interface; mutations are user notifications and namespace joins.
    \\interface org.systemd.kerneld
    \\# Identity of a single kernel image. Two kernels with the same release but
    \\# different build_id or image_hash are different identities.
    \\type KernelIdentity (
    \\  release: string,
    \\  version: string,
    \\  build_id: string,
    \\  architecture: string,
    \\  image_hash: ?string,
    \\  image_path: string,
    \\  signature_status: ?string,
    \\  source: string
    \\)
    \\# Reboot requirement aggregated from independent signals.
    \\type RebootRequired (
    \\  required: bool,
    \\  severity: string,
    \\  reasons: []string,
    \\  running: KernelIdentity,
    \\  boot_target: KernelIdentity
    \\)
    \\# Aggregated kernel health.
    \\type HealthState (
    \\  level: string,
    \\  reasons: []string,
    \\  taint: []string,
    \\  recent_events: []string
    \\)
    \\# Full kernel state snapshot.
    \\type KernelState (
    \\  running: KernelIdentity,
    \\  boot_target: KernelIdentity,
    \\  installed: []KernelIdentity,
    \\  default_changed: bool,
    \\  running_removed_from_disk: bool,
    \\  newer_installed: bool,
    \\  reboot: RebootRequired,
    \\  initramfs: string,
    \\  microcode: string,
    \\  health: HealthState,
    \\  security: []string,
    \\  crash_last_boot: string,
    \\  policy_violations: []string
    \\)
    \\# A single event in the append-only history.
    \\type Event (
    \\  timestamp_usec: int,
    \\  kind: string,
    \\  severity: string,
    \\  summary: string,
    \\  kernel_release: string
    \\)
    \\# A loaded Linux kernel module.
    \\type KernelModule (
    \\  name: string,
    \\  size: int,
    \\  refcount: int,
    \\  dependencies: []string,
    \\  state: string,
    \\  tainted: bool
    \\)
    \\# A kernel command-line or module parameter.
    \\type KernelParameter (
    \\  name: string,
    \\  value: string,
    \\  scope: string,
    \\  module: string
    \\)
    \\# State of kexec and kdump (the kexec crash kernel).
    \\type KexecStatus (
    \\  kexec_loaded: bool,
    \\  crash_loaded: bool,
    \\  crash_size: int,
    \\  load_disabled: bool,
    \\  crashkernel: string
    \\)
    \\# A Linux kernel namespace shared by a group of processes.
    \\type Namespace (
    \\  kind: string,
    \\  inode: int,
    \\  id: string,
    \\  processes: []int
    \\)
    \\# A detection failure. Reason is always one of the ten defined reasons.
    \\type DetectionError (
    \\  field: string,
    \\  reason: string
    \\)
    \\# Returns the full state together with all detection failures.
    \\method GetState() -> (state: KernelState, errors: []DetectionError)
    \\# Returns the running kernel identity.
    \\method GetRunning() -> (running: KernelIdentity, errors: []DetectionError)
    \\# Returns the boot target and the source that resolved it.
    \\method GetBootTarget() -> (boot_target: KernelIdentity, source: string)
    \\# Returns every kernel image found on disk.
    \\method GetInstalled() -> (installed: []KernelIdentity)
    \\# Returns the aggregated reboot requirement.
    \\method GetRebootRequired() -> (reboot: RebootRequired)
    \\# Returns aggregated health information.
    \\method GetHealth() -> (health: HealthState)
    \\# Returns the capability matrix.
    \\method GetCapabilities() -> (capabilities: [string]string, errors: []DetectionError)
    \\# Returns the security state.
    \\method GetSecurity() -> (security: [string]string, errors: []DetectionError)
    \\# Returns the most recent history events.
    \\method GetHistory(limit: ?int) -> (events: []Event)
    \\# Returns a human readable record for each known boot.
    \\method GetBootHistory() -> (records: []string)
    \\# Streams events. Callers must set more=true.
    \\method Monitor() -> (event: Event)
    \\# Sends a wall notification to the given users, or to all users when the list
    \\# is empty. Respects notification de-duplication unless message is provided.
    \\# Only callers with access to the daemon socket are accepted.
    \\method NotifyUsers(users: []string, message: ?string) -> (delivered: int)
    \\# Returns the loaded kernel modules and their basic diagnostics.
    \\method ListModules() -> (modules: []KernelModule, errors: []DetectionError)
    \\# Returns kernel command-line parameters and module parameters.
    \\method ListParams() -> (params: []KernelParameter, errors: []DetectionError)
    \\# Returns the kexec and kdump status and the crashkernel reservation parameter.
    \\method GetKexec() -> (kexec: KexecStatus, errors: []DetectionError)
    \\# Returns every kernel namespace visible through /proc, grouped by kind and inode.
    \\method ListNamespaces() -> (namespaces: []Namespace, errors: []DetectionError)
    \\# Runs a command inside the namespaces of a target process. An empty kinds list
    \\# joins all supported namespaces that the process has.
    \\method JoinNamespaces(pid: int, kinds: []string, command: []string) -> (exit_code: int, stdout: string, stderr: string)
    \\# Liveness check.
    \\method Ping() -> ()
    \\# Returned when a notification request cannot be satisfied.
    \\error NotificationFailed (reason: string)
    \\# Returned when a namespace join request cannot be satisfied.
    \\error NamespaceJoinFailed (reason: string)
    \\
;
pub const KernelIdentity = struct {
    release: []const u8,
    version: []const u8,
    build_id: []const u8,
    architecture: []const u8,
    image_hash: ?[]const u8,
    image_path: []const u8,
    signature_status: ?[]const u8,
    source: []const u8,
};
pub const RebootRequired = struct {
    required: bool,
    severity: []const u8,
    reasons: []const []const u8,
    running: KernelIdentity,
    boot_target: KernelIdentity,
};
pub const HealthState = struct {
    level: []const u8,
    reasons: []const []const u8,
    taint: []const []const u8,
    recent_events: []const []const u8,
};
pub const KernelState = struct {
    running: KernelIdentity,
    boot_target: KernelIdentity,
    installed: []const KernelIdentity,
    default_changed: bool,
    running_removed_from_disk: bool,
    newer_installed: bool,
    reboot: RebootRequired,
    initramfs: []const u8,
    microcode: []const u8,
    health: HealthState,
    security: []const []const u8,
    crash_last_boot: []const u8,
    policy_violations: []const []const u8,
};
pub const Event = struct {
    timestamp_usec: i64,
    kind: []const u8,
    severity: []const u8,
    summary: []const u8,
    kernel_release: []const u8,
};
pub const KernelModule = struct {
    name: []const u8,
    size: i64,
    refcount: i64,
    dependencies: []const []const u8,
    state: []const u8,
    tainted: bool,
};
pub const KernelParameter = struct {
    name: []const u8,
    value: []const u8,
    scope: []const u8,
    module: []const u8,
};
pub const KexecStatus = struct {
    kexec_loaded: bool,
    crash_loaded: bool,
    crash_size: i64,
    load_disabled: bool,
    crashkernel: []const u8,
};
pub const Namespace = struct {
    kind: []const u8,
    inode: i64,
    id: []const u8,
    processes: []const i64,
};
pub const DetectionError = struct {
    field: []const u8,
    reason: []const u8,
};
pub const GetState = struct {
    pub const Parameters = struct {};
    pub const ReturnType = struct {
        state: KernelState,
        errors: []const DetectionError,
    };
};
pub const GetRunning = struct {
    pub const Parameters = struct {};
    pub const ReturnType = struct {
        running: KernelIdentity,
        errors: []const DetectionError,
    };
};
pub const GetBootTarget = struct {
    pub const Parameters = struct {};
    pub const ReturnType = struct {
        boot_target: KernelIdentity,
        source: []const u8,
    };
};
pub const GetInstalled = struct {
    pub const Parameters = struct {};
    pub const ReturnType = struct {
        installed: []const KernelIdentity,
    };
};
pub const GetRebootRequired = struct {
    pub const Parameters = struct {};
    pub const ReturnType = struct {
        reboot: RebootRequired,
    };
};
pub const GetHealth = struct {
    pub const Parameters = struct {};
    pub const ReturnType = struct {
        health: HealthState,
    };
};
pub const GetCapabilities = struct {
    pub const Parameters = struct {};
    pub const ReturnType = struct {
        capabilities: std.StringHashMapUnmanaged([]const u8),
        errors: []const DetectionError,
    };
};
pub const GetSecurity = struct {
    pub const Parameters = struct {};
    pub const ReturnType = struct {
        security: std.StringHashMapUnmanaged([]const u8),
        errors: []const DetectionError,
    };
};
pub const GetHistory = struct {
    pub const Parameters = struct {
        limit: ?i64,
    };
    pub const ReturnType = struct {
        events: []const Event,
    };
};
pub const GetBootHistory = struct {
    pub const Parameters = struct {};
    pub const ReturnType = struct {
        records: []const []const u8,
    };
};
pub const Monitor = struct {
    pub const Parameters = struct {};
    pub const ReturnType = struct {
        event: Event,
    };
};
pub const NotifyUsers = struct {
    pub const Parameters = struct {
        users: []const []const u8,
        message: ?[]const u8,
    };
    pub const ReturnType = struct {
        delivered: i64,
    };
};
pub const ListModules = struct {
    pub const Parameters = struct {};
    pub const ReturnType = struct {
        modules: []const KernelModule,
        errors: []const DetectionError,
    };
};
pub const ListParams = struct {
    pub const Parameters = struct {};
    pub const ReturnType = struct {
        params: []const KernelParameter,
        errors: []const DetectionError,
    };
};
pub const GetKexec = struct {
    pub const Parameters = struct {};
    pub const ReturnType = struct {
        kexec: KexecStatus,
        errors: []const DetectionError,
    };
};
pub const ListNamespaces = struct {
    pub const Parameters = struct {};
    pub const ReturnType = struct {
        namespaces: []const Namespace,
        errors: []const DetectionError,
    };
};
pub const JoinNamespaces = struct {
    pub const Parameters = struct {
        pid: i64,
        kinds: []const []const u8,
        command: []const []const u8,
    };
    pub const ReturnType = struct {
        exit_code: i64,
        stdout: []const u8,
        stderr: []const u8,
    };
};
pub const Ping = struct {
    pub const Parameters = struct {};
    pub const ReturnType = struct {};
};
pub const NotificationFailed = struct {
    pub const error_name = interface.name ++ ".NotificationFailed";
    reason: []const u8,
};
pub const NamespaceJoinFailed = struct {
    pub const error_name = interface.name ++ ".NamespaceJoinFailed";
    reason: []const u8,
};
