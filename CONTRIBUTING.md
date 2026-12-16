# Contributing to systemd-kerneld

Thank you for your interest in improving `systemd-kerneld`. This project is a
Zig daemon plus the `kernelctl` varlink client, and it is developed with a
small, local test loop.

By participating, you agree to follow the [Code of Conduct](CODE_OF_CONDUCT.md).

## Before you start

- Read [README.md](README.md), [INSTALL.md](INSTALL.md), and
  [AGENTS.md](AGENTS.md). `AGENTS.md` documents the repository conventions and
  the test policy.
- For a large behavior change, a new varlink method, or a change to the
  configuration format, open an issue first so the design can be discussed.
- Do not report security vulnerabilities in a public issue. Use the
  repository host's private security reporting channel, or contact a maintainer
  directly if no private channel is available.
- Keep unrelated cleanup and formatting changes in separate commits.

## Development environment

The required tools are:

- Linux
- Zig **0.14.1** (installed by the repository setup script)
- `make`
- `python3` with the `venv` module, for `make setup`
- `xsltproc` and the DocBook XSL stylesheets, for the manual pages
- `varlinkctl` (optional), for inspecting the IPC interface during development

Create the pinned toolchain and build the project:

```sh
make setup
make
```

Useful checks:

```sh
./.zig-toolchain/ziglang/zig build
./.zig-toolchain/ziglang/zig build test
./.zig-toolchain/ziglang/zig build integration
make -C man
```

`zig build integration` starts the real daemon on a private socket and does not
need root. It installs the binaries into `zig-out/bin` before running.

## Code guidelines

- Use the pinned compiler at `.zig-toolchain/ziglang/zig`. Do not build with a
  newer `zig` from `PATH`.
- `kernelctl` is a varlink client only. It must not read `/proc`, `/sys`, or
  `/boot` directly.
- Probe filesystem access belongs in `src/systemd-kerneld/state/` and must go through
  `src/systemd-kerneld/state/roots.zig` so that `KERNELD_*_ROOT` fixtures continue to work.
- Keep all ANSI styling in `src/lib/style.zig` and output formatting in
  `src/kernelctl/format.zig`.
- Configuration is reporting-only. Do not make the daemon change kernel,
  boot-loader, or host state from `kerneld.conf`.
- Use the `DetectionError` reasons from `src/systemd-kerneld/state/errors.zig`. Never emit a
  bare `Unknown`.
- User-facing strings are American English.
- If you change `interfaces/org.systemd.kerneld.varlink`, run
  `./.zig-toolchain/ziglang/zig build generate` and include the regenerated
  `src/lib/ipc/generated/org.systemd.kerneld.zig`. Do not edit generated files by
  hand.
- Run `zig fmt` on the files you changed.

## Tests

Follow the test policy in [AGENTS.md](AGENTS.md). In particular:

- Do not add a test unless reverting the code change would make the test fail.
- Test structured contracts: exit codes, `--json` response shape, event kinds,
  severity/reason/source codes, and ANSI/emoji emission.
- Do not test human-readable wording, literal version numbers, constants, or
  third-party framework behavior.
- Assert behavior at the layer that owns it. Do not duplicate the same contract
  in unit and integration tests.

Update `tests/integration.zig` when the `--json` response shape or event kinds
change.

## Documentation

- Manual pages are DocBook XML under `man/`. English sources are in `man/*.xml`
  and Simplified Chinese sources are in `man/zh_CN/*.xml`.
- When changing a manual page, update both language versions and run
  `make -C man`. If `xmllint` is available, validate the sources with
  `xmllint --noout man/*.xml man/zh_CN/*.xml`.
- When changing installation behavior, update both `INSTALL.md` and
  `INSTALL.zh_CN.md`.
- When changing user-visible behavior, update `README.md` and
  `README.zh_CN.md` as needed.

## Pull requests

- Keep each pull request focused on one problem.
- Explain what changed, why it is needed, and which checks you ran.
- Include tests or documentation changes when the behavior requires them.
- Do not include unrelated formatting or generated-file churn.
- Be responsive to review comments. If a review request is unclear, ask for
  clarification rather than guessing.

## License

Contributions are accepted under the GNU General Public License, version 2 or
later (`GPL-2.0-or-later`). See [LICENSE](LICENSE). By submitting a change, you
confirm that you have the right to license it under these terms.
