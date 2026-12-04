# Installing systemd-kerneld

English | [简体中文](INSTALL.zh_CN.md)

This document describes a system-wide installation from source. For a local,
unprivileged test run, see [README.md](README.md).

## Requirements

`systemd-kerneld` is a Linux daemon. The shipped units and socket activation
require systemd; the binaries can also be run manually on a system without
systemd.

Build requirements:

- Zig **0.14.1**, installed through the repository setup script
- `make`
- `python3` with the `venv` module, for `make setup`
- `xsltproc` and the DocBook XSL stylesheets, for the manual pages

`varlinkctl` is optional and useful for inspecting the varlink interface.
Package names for the DocBook tools vary between distributions; install the
packages that provide `xsltproc` and the DocBook XSL stylesheets.

## Build and install

From the repository root:

```sh
make setup
make
./.zig-toolchain/ziglang/zig build test
./.zig-toolchain/ziglang/zig build integration
make -C man
sudo make install
```

`make install` also builds the binaries and manual pages if needed. It installs
the English pages and, by default, the Simplified Chinese pages.

The default installation locations are:

| Path | Contents |
| --- | --- |
| `/usr/lib/systemd/systemd-kerneld` | daemon binary |
| `/usr/bin/kernelctl` | command-line client |
| `/usr/lib/systemd/system/systemd-kerneld.service` | service unit |
| `/usr/lib/systemd/system/systemd-kerneld.socket` | socket unit |
| `/etc/systemd/kerneld.conf` | example configuration |
| `/usr/share/man/man{1,5,8}` | English manual pages and aliases |
| `/usr/share/man/zh_CN/man{1,5,8}` | Simplified Chinese manual pages and aliases |

`make install` installs the example configuration over
`/etc/systemd/kerneld.conf`. Back up any local changes before reinstalling or
upgrading.

The daemon's state directory is `/var/lib/systemd-kerneld` when it is started by
the shipped service unit. systemd creates and manages that directory.

## Custom paths and packaging

The install paths can be overridden:

```sh
make
make install DESTDIR="$pkgdir"
```

Common variables are:

| Variable | Default | Purpose |
| --- | --- | --- |
| `PREFIX` | `/usr` | installation prefix |
| `BINDIR` | `$(PREFIX)/bin` | `kernelctl` location |
| `LIBDIR` | `$(PREFIX)/lib` | daemon and unit location |
| `UNITDIR` | `$(LIBDIR)/systemd/system` | systemd unit directory |
| `CONFDIR` | `/etc/systemd` | configuration directory |
| `MANDIR` | `$(PREFIX)/share/man` | manual page root |
| `LANGUAGES` | `zh_CN` | translated manual pages to install |
| `DESTDIR` | empty | staging root for packaging |

The shipped `systemd-kerneld.service` hard-codes
`ExecStart=/usr/lib/systemd/systemd-kerneld`. If you change `PREFIX` or
`LIBDIR`, update that line before installing, or provide a compatible symlink.
`DESTDIR` alone does not require changing the unit.

To install only English manual pages:

```sh
sudo make install LANGUAGES=
```

## Enable and start

Reload systemd after installing or updating the units, then enable socket
activation:

```sh
sudo systemctl daemon-reload
sudo systemctl enable --now systemd-kerneld.socket
kernelctl ping
kernelctl status
```

The first client connection starts `systemd-kerneld.service` through the socket.
To use the service without socket activation instead:

```sh
sudo systemctl disable --now systemd-kerneld.socket
sudo systemctl enable --now systemd-kerneld.service
```

Choose one mode. Socket activation is recommended because it starts the daemon
only when a client connects.

## Verify the installation

```sh
systemctl status systemd-kerneld.socket
systemctl status systemd-kerneld.service
journalctl -u systemd-kerneld.service -b
kernelctl health
varlinkctl introspect /run/systemd/io.systemd.Kernel
```

`varlinkctl introspect` should list the full
`org.systemd.kerneld` interface, including the standard
`org.varlink.service` methods.

Manual pages are available after installation:

```sh
man 1 kernelctl
man 5 kerneld.conf
man 8 systemd-kerneld
LANG=zh_CN.UTF-8 man 1 kernelctl
```

## Configuration

The daemon reads `/etc/systemd/kerneld.conf` at startup. Files in
`/etc/systemd/kerneld.conf.d/*.conf` are merged after the main file in
lexicographic order. A missing main file or drop-in directory is not an error.

Configuration is reporting-only; it does not modify the kernel or boot loader.
See `kerneld.conf(5)` for the available keys. Restart the service after changing
the configuration:

```sh
sudo systemctl restart systemd-kerneld.service
```

`SYSTEMD_KERNELD_CONFIG` overrides the main configuration path for tests and
containers. The corresponding drop-in directory is `<path>.d`.

## Uninstall

There is no top-level uninstall target. Stop and disable the units first, then
remove the installed files:

```sh
sudo systemctl disable --now systemd-kerneld.socket systemd-kerneld.service
sudo make -C man uninstall
sudo rm -f /usr/lib/systemd/systemd-kerneld
sudo rm -f /usr/bin/kernelctl
sudo rm -f /usr/lib/systemd/system/systemd-kerneld.service
sudo rm -f /usr/lib/systemd/system/systemd-kerneld.socket
sudo systemctl daemon-reload
```

The configuration and persisted state are intentionally left in place:

```sh
# Remove these only if you no longer need the configuration or history.
sudo rm -f /etc/systemd/kerneld.conf
sudo rm -rf /var/lib/systemd-kerneld
```

If you installed with a custom `PREFIX`, `LIBDIR`, or `CONFDIR`, adjust the
paths above accordingly.

## Troubleshooting

### `kernelctl: Cannot reach systemd-kerneld`

Check that the socket unit is active and that the service did not fail:

```sh
systemctl status systemd-kerneld.socket
systemctl status systemd-kerneld.service
journalctl -u systemd-kerneld.service -b
```

If you are using a private daemon, set `KERNELD_SOCKET` to its socket path.

### Permission denied

The root daemon socket is mode `0600`. `kernelctl` normally re-runs itself
through `pkexec` when it cannot connect. If no polkit agent is available, run
the command as root or pass `--no-ask-password` to see the original error
without an authentication attempt.

### Health is `WARNING`

A warning is not an installation failure. It can be caused by kernel taint,
out-of-tree or unsigned modules, a kernel warning in the log, or correctable
hardware errors. Inspect it with:

```sh
kernelctl health
kernelctl health --json
```

### Manual pages are missing

Install the DocBook tools and reinstall the pages:

```sh
make -C man
sudo make -C man install
```

If `man` does not find a page, refresh the manual page cache
(`sudo mandb`) or check `MANPATH`.
