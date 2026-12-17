# AGENTS.md

`systemd-kerneld` is a Zig daemon plus the `kernelctl` varlink CLI. `README.md`
describes the architecture, command surface, and deliberate deviations; read it
before changing behavior.

## Toolchain and commands

Use the pinned compiler, never `zig` from `PATH`; newer compilers fail against
the pinned dependencies and the vendored zig-varlink.

```sh
./.zig-toolchain/ziglang/zig build            # binaries -> zig-out/bin, units -> zig-out/share/systemd-kerneld
./.zig-toolchain/ziglang/zig build test       # unit + fixture tests
./.zig-toolchain/ziglang/zig build integration
./.zig-toolchain/ziglang/zig build generate   # interfaces/*.varlink -> src/lib/ipc/generated/*.zig
make -C man                                   # English + zh_CN man pages -> man/build (needs xsltproc)
```

- The toolchain directory is not checked in. Recreate it by installing the
  Python package `ziglang==0.14.1` and copying its `ziglang/` directory to
  `.zig-toolchain/`.
- Unit tests are inline `test` blocks under `src/**`. A test-bearing module
  must be imported in `src/tests.zig` or it silently does not run.
  `tests/unit.zig` is not referenced by `build.zig`; do not add tests there.
- `zig build integration` is a single test that installs and starts the real
  daemon on a private socket, then asserts exit codes, event kinds
  (`monitor_started`, ...), and the `--json` response shape — never the
  human-readable output wording (see `## Test rules`). Update it when the
  `--json` shape or event kinds change. It needs no root.
- There is no CI, lint, or formatter config: verification is `zig fmt` plus
  the four build steps above, and `make -C man` when a man page changes.
  Translated pages live in `man/zh_CN/` and must be kept in sync with the
  English sources.

## Test rules

Unit test policy mirrors `~/Projects/systema/systema/AGENTS.md`
(`## Test rules`); the rules below apply to this repo, with the
output-wording rule as a repo-specific addition.

### Do not add tests by default

Do not add a test unless all of the following hold:

1. Reverting this code change would make the test fail.
2. It asserts hard-coded expected behavior, not implementation details
   or copied logic.
3. It runs at the single layer that owns the behavior (unit/integration/
   E2E do not cover the same contract twice).
4. Type checking, schema validation, or an existing test does not already
   cover the behavior.

### Forbidden test patterns (delete them if they already exist; do not update them)

- Testing literal version numbers, constants, or configuration fields.
- Testing whether human-readable message text is "text" or non-empty.
- **Testing output wording** — status-card lines, labels such as
  `Boot target` / `Running kernel`, notification or wall message bodies.
  Wording is not a contract and changes freely; assert structured data
  instead (`--json` shape, severity/reason/source codes, exit codes,
  ANSI/emoji emission).
- Testing the behavior of a framework, library, or third-party tool
  instead of this project's own code.
- Tautological assertions (asserting a value equals itself, or asserting
  that a mock called the method it mocks).
- Tests written only to raise coverage numbers, without targeting a
  concrete failure mode.

### Cleanup authorization

When modifying any module, if you find the patterns above, report them to
the user promptly and let the user decide whether to clean them up.

## Architecture

- Wire contract: `interfaces/org.systemd.kerneld.varlink`.
  `src/lib/ipc/generated/org.systemd.kerneld.zig` is checked in and generated;
  regenerate it after interface edits, never edit it by hand.
- `kernelctl` is a varlink client only and must not read `/proc` or `/boot`
  directly. The daemon answers from an in-memory snapshot refreshed by a
  polling timer (default 30 s). Inotify watches on `/boot`,
  `/usr/lib/modules`, and efivarfs only shorten the wait for the next refresh
  (debounced); the timer remains the fallback for lost events and firmware
  writes that bypass the VFS.
- All probe filesystem access must go through `src/systemd-kerneld/state/roots.zig` (`Roots`),
  never hardcoded `/proc`, `/sys`, or `/boot`. `KERNELD_{PROC,SYS,BOOT,
  EFIVARS,RUN,DEV,ROOT}_ROOT` redirect probes at fixtures; `KERNELD_SOCKET`,
  `KERNELD_STATE_DIR`, and `KERNELD_PROBE_INTERVAL_SEC` configure runtime.
- All ANSI styling lives in `src/lib/style.zig`; output formatting lives in
  `src/kernelctl/format.zig`. Color is disabled when the target stream is not a TTY
  or `NO_COLOR` is set; the daemon's console log target checks stderr. Emoji
  are disabled for `--plain` and `TERM=dumb`.
- Log level and target resolution live in `src/systemd-kerneld/daemon/logging.zig`. The
  priority is `--log-level`/`--log-target`, then `systemd.log_level=`/
  `systemd.log_target=` on the kernel command line, then
  `SYSTEMD_LOG_LEVEL`/`SYSTEMD_LOG_TARGET`, then `[Manager] LogLevel=`/
  `LogTarget=` in `/etc/systemd/system.conf` and its drop-ins. The journal
  backend uses the vendored `journalz` library.
- All user-facing strings are American English. Never emit a bare `Unknown`;
  probe failures are `DetectionError` variants from `src/systemd-kerneld/state/errors.zig`.
- Configuration is reporting-only and is read at startup and on SIGHUP from
  `/etc/systemd/kerneld.conf` plus `/etc/systemd/kerneld.conf.d/*.conf`
  (lexicographic order, scalar keys last-wins, list keys appended and
  de-duplicated). A missing file is never created. `SYSTEMD_KERNELD_CONFIG`
  overrides the main file path; its drop-in directory is `<path>.d`.
- Persisted state (`history.jsonl`, `boot.json`, `notify.json`) lives in the
  daemon state directory. Otherwise the daemon is stateless across restarts and
  recomputes probes from the filesystem.
- `varlinkctl introspect /run/systemd/io.systemd.Kernel` and
  `varlinkctl call ... org.systemd.kerneld.GetState '{}'` are the quickest IPC
  debugging aids.

## Dependencies

- `vendor/zig-varlink` is patched for Zig 0.14; do not replace it with the
  upstream release. `build.zig.zon` pins `yazap` and `ansi_term` by hash.
- `.deps/` is a stale local checkout and gitignored; the build resolves
  dependencies from `build.zig.zon`, so edits under `.deps/` have no effect.

## Running locally

```sh
mkdir -p /tmp/kd/state
./zig-out/bin/systemd-kerneld --socket /tmp/kd/io.systemd.Kernel \
    --state-dir /tmp/kd/state --interval 30
KERNELD_SOCKET=/tmp/kd/io.systemd.Kernel ./zig-out/bin/kernelctl status
```

As root the default socket is `/run/systemd/io.systemd.Kernel`; the units in
`conf/` use socket activation, `Type=notify`, and a 60 s watchdog.
