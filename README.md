# systemd-kerneld

English | [简体中文](README.zh_CN.md)

`systemd-kerneld` is a small daemon that owns kernel state and lifecycle
questions on a Linux system, and `kernelctl` is its command-line client. Both
speak [varlink](https://varlink.org/) over an `AF_UNIX` socket; the daemon
serves a cached snapshot that it re-probes periodically, and the CLI never
reads `/proc` or `/boot` for its answers.

See `man/` for the manual pages and [INSTALL.md](INSTALL.md) for system-wide
installation and service setup.

## Toolchain

Zig **0.14.1** is required. The repository is built with a pinned toolchain at
`.zig-toolchain/ziglang/zig`, which is not checked in (`.gitignore`). The
simplest way to create it is `make setup` (or `./setup-zig.sh`), which installs
the Python package `ziglang==0.14.1` and copies its `ziglang/` directory to
`.zig-toolchain/`. You can also do that by hand. A newer development build on
`PATH` is not supported by the pinned dependencies.

- `yazap` 0.6.3 for argument parsing
- `ansi_term` 0.1.0 for ANSI styling
- `vendor/journalz` vendored at the last revision that builds on Zig 0.14.
  Current journalz releases target Zig 0.16/0.17. The only local change is an
  optional journal socket path so `KERNELD_RUN_ROOT` also redirects journald.
- `vendor/zig-varlink` vendored in-tree because upstream has no Zig 0.14
  release; the 0.13 sources were adapted for Zig 0.14 (`@typeInfo` tags and
  pointer-size enum names). `src/lib/ipc/generated/` is checked in so a normal
  build does not re-run the scanner.

## Build, test, run

```sh
./.zig-toolchain/ziglang/zig build
./.zig-toolchain/ziglang/zig build test          # unit + fixture tests
./.zig-toolchain/ziglang/zig build integration   # daemon + CLI round trip
./.zig-toolchain/ziglang/zig build generate      # regenerate varlink bindings
```

Artifacts land in `zig-out/bin`.

Build and install the manual pages with `man/Makefile`. The build requires
`xsltproc` and the DocBook XSL stylesheets. English pages are built from
`man/*.xml`, and Simplified Chinese pages from `man/zh_CN/*.xml`. Both are
installed, with the Chinese pages under `$(MANDIR)/zh_CN/man{1,5,8}`. The
top-level `make install` also installs them:

```sh
make -C man
make -C man install          # $(DESTDIR)$(PREFIX)/share/man, default /usr
```

Set `LANGUAGES=` to build only English pages, for example
`make -C man LANGUAGES= install`. With the Chinese pages installed, select
them with `LANG=zh_CN.UTF-8 man 1 kernelctl`.

Run unprivileged against a private socket and state directory:

```sh
mkdir -p /tmp/kd/state
./zig-out/bin/systemd-kerneld \
    --socket /tmp/kd/io.systemd.Kernel \
    --state-dir /tmp/kd/state \
    --interval 30

KERNELD_SOCKET=/tmp/kd/io.systemd.Kernel ./zig-out/bin/kernelctl status
KERNELD_SOCKET=/tmp/kd/io.systemd.Kernel ./zig-out/bin/kernelctl monitor
```

As root the daemon defaults to `/run/systemd/io.systemd.Kernel`, registers a
compatibility symlink at `/run/systemd-kerneld/io.systemd.Kernel`, and links
the socket into `/run/varlink/registry/`. The `conf/` units use socket
activation (`LISTEN_FDS` is honored), `Type=notify`, and a 60 s watchdog.

Probes accept overrides for tests and containers:
`KERNELD_PROC_ROOT`, `KERNELD_SYS_ROOT`, `KERNELD_BOOT_ROOT`,
`KERNELD_EFIVARS_ROOT`, `KERNELD_RUN_ROOT`, `KERNELD_DEV_ROOT`,
`KERNELD_ROOT`, plus `KERNELD_STATE_DIR`, `KERNELD_SOCKET`, and
`KERNELD_PROBE_INTERVAL_SEC`.

Configuration is read from `/etc/systemd/kerneld.conf` at startup and reloaded
on `SIGHUP` (`systemctl reload systemd-kerneld`); a missing
file is not an error and is never created. `make install` installs the example
as `/etc/systemd/kerneld.conf`; override the directory with `CONFDIR=`.
Drop-ins in
`/etc/systemd/kerneld.conf.d/*.conf` are merged after the main file in
lexicographic order. `SYSTEMD_KERNELD_CONFIG` overrides the main file path for
tests and containers, and its drop-in directory is `<path>.d`. When the kernel
health level becomes `warning`, the daemon notifies all permitted users using
the same delivery policy as kernel-update notifications; set
`[Notify] HealthWarning=no` to disable this notification.

Log level and log target are resolved at startup, in the same priority order:
`--log-level`/`--log-target`, then `systemd.log_level=`/`systemd.log_target=`
on the kernel command line, then `SYSTEMD_LOG_LEVEL`/`SYSTEMD_LOG_TARGET`,
then `[Manager] LogLevel=`/`LogTarget=` in `/etc/systemd/system.conf` and its
`/etc/systemd/system.conf.d/*.conf` drop-ins. Accepted targets are `console`,
`console-prefixed`, `kmsg`, `journal`, `journal-or-kmsg`, `auto` (the default:
console when stderr is a terminal, otherwise journal-or-kmsg), and `null`.
Console log messages contain only the message, with no time or level prefix.
When stderr is a terminal they are colored by severity: debug cyan, info bold
white, warning yellow, error red. `kernelctl monitor` uses the same rule on
stdout, with critical events in bold red. The `journal` backend writes through
the vendored `journalz` library.

## Command surface

```text
kernelctl status              summary card (default command)
kernelctl running             running kernel identity
kernelctl boot                boot target identity and selection source
kernelctl installed           installed kernel images
kernelctl reboot              reboot requirement and reasons
kernelctl health              health level, taint, recent events
kernelctl security            security state
kernelctl capabilities        capability matrix
kernelctl kexec               kexec and kdump status
kernelctl history [--limit N] recent events, newest first
kernelctl boot-history        boot, crash, fallback and reboot records
kernelctl monitor             stream Monitor events, reconnecting on restart
kernelctl list-modules        loaded kernel modules and diagnostics
kernelctl list-params         kernel command-line and module parameters
kernelctl list-namespaces [--kind KIND]... [--pid PID]
                              kernel namespaces and their processes
kernelctl join-namespaces --pid PID [--kind KIND]... -- COMMAND...
kernelctl notify [--user U] [--force]
kernelctl ping
```

With the exception of `monitor`, every command accepts `--json` (prints the
raw varlink response), `--plain` (no color or emoji), `--no-color` (no color),
`--no-pager` (do not start a pager), `--no-ask-password` (never run through
polkit), and `--socket PATH`. `monitor` always streams events. On an
interactive terminal, command output is sent through a pager implemented in
`src/libpager` and modeled on `systemctl`'s pager: `SYSTEMD_PAGER`/`PAGER`
select the pager (empty or `cat` disables it, and environment-selected pagers
are honored only when `SYSTEMD_PAGERSECURE` is set), with fallbacks to
`pager`, `less`, `more`, and a built-in copier; `SYSTEMD_LESS` and
`SYSTEMD_LESSCHARSET` adjust `less`. `monitor` and `join-namespaces` bypass the
pager. Color is also disabled when stdout is not a TTY or `NO_COLOR` is set;
emoji are disabled for `--plain` and `TERM=dumb`. Styling is centralized in
`src/lib/style.zig`.

`varlinkctl introspect /run/systemd/io.systemd.Kernel` works and lists the
full interface, including the standard `org.varlink.service` methods.
`varlinkctl call ... org.systemd.kerneld.GetState '{}'` is a useful debugging
aid.

## Detection errors

Every probe failure is reported as a `DetectionError` with one of:
`not_supported`, `permission_denied`, `not_applicable_in_environment`,
`data_absent`, `bootloader_unrecognized`, `capability_absent`,
`container_restricted`, `virtualization_restricted`, `probe_failed`, or
`data_inconsistent`. `kernelctl status` lists them as detection notes; no
output path emits a bare `Unknown`.

When EFI loader variables and `loader.conf` cannot identify the boot target,
the target is reported as the running kernel with source `unrecognized` and a
`bootloader_unrecognized` error, rather than guessing a different entry.

## Persistence

State lives in the daemon's state directory (`/var/lib/systemd-kerneld` under
systemd):

- `history.jsonl`: append-only event log
- `boot.json`: previous boot outcome, crash flag, boot count
- `notify.json`: notification de-duplication state

## Tests and known deviations

Current checks: unit/fixture tests (`zig build test`) and one end-to-end
integration test (`zig build integration`) that starts the daemon on a private
socket, checks `Ping`, `GetState` JSON, plain output, boot history, and the
monitor stream; unit tests cover the colored status card. `varlinkctl introspect` and
`varlinkctl call` were also verified against a running daemon.

Deviations from the original implementation contract:

1. The pinned toolchain is Zig 0.14.1, not a 0.15-era compiler. The target was
   specified as "0.14/0.15-era stable"; the pinned dependencies and the
   vendored zig-varlink are stable on 0.14.1.
2. zig-varlink is vendored and patched instead of libvarlink. The interface,
   framing, and `org.varlink.service` behavior are interoperable, as verified
   with `varlinkctl`.
3. `ansi_term` is used for styling (the original contract allows either `uni`
   or `ansi-term`); `uni` was not vendored.
4. inotify watches on `/boot`, `/usr/lib/modules`, and efivarfs only shorten
   the delay until the next refresh (debounced by 250 ms). The periodic timer
   (default 30 s) remains the fallback for lost events, queue overflow, and
   firmware writes that bypass the VFS, so requests still never read those
   trees synchronously.
5. The varlink `NotifyUsers` method has no `force` field (the interface shape
   is kept exactly as specified). `kernelctl notify --force` sends an empty
   message, which the daemon treats as "force the standard template and skip
   de-duplication". A non-empty custom message also bypasses de-duplication,
   because it cannot be represented in the persisted notification tuple.
6. `KernelState` carries the required `policy_violations` field, produced from
   the `[Require]` and `[Taint]` sections of `kerneld.conf`.
7. No systemd/root/EFI host is available in this environment, so privileged
   socket registration, wall delivery to real sessions, boot-loader variables,
   and pstore behavior are covered by fixtures and unit tests rather than by
   live hardware. The wall test exercises utmp parsing, filtered TTY
   delivery, and the all-TTY fallback with synthetic records.
8. The original contract says the daemon never emits color. A later
   requirement makes the daemon's console log target color messages by
   severity when stderr is a TTY, so that rule applies to `kernelctl` output
   and to daemon console logging through the shared `src/lib/style.zig`
   policy.

## Contributing

Contributions are welcome. Read [CONTRIBUTING.md](CONTRIBUTING.md) and
[CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md) before opening a change.

## License

`systemd-kerneld` is licensed under the GNU General Public License, version 2
or later (`GPL-2.0-or-later`). See [LICENSE](LICENSE).
