# Vendored journalz

Source: <https://codeberg.org/jcollie/journalz>, commit `2597bfe`
("fix Zig 0.14 compatibility"), MIT licensed (see `LICENSE`).

The current journalz main branch targets Zig 0.17 and uses `std.Io`; this
revision is the last one that builds with the Zig 0.14.1 toolchain pinned by
this repository. `src/Logger.zig` adds `initPath()` so systemd-kerneld can
point the journal socket at `KERNELD_RUN_ROOT`, and `init()` now calls it.
Upstream test blocks were removed so this project's test runner does not
exercise third-party code or write to a real journal. The wire format and
memfd/sealed-message path are unchanged.
