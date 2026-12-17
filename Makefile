# systemd-kerneld build helper.
#
# The pinned Zig 0.14.1 toolchain is installed by `make setup`; never use the
# `zig` found on PATH, since the pinned dependencies and vendored zig-varlink
# do not build with newer compilers.

ZIG ?= ./.zig-toolchain/ziglang/zig
# Release build by default; override with e.g. `make OPTIMIZE=ReleaseSafe`.
OPTIMIZE ?= ReleaseFast

# The shipped unit files hard-code /usr/lib/systemd/systemd-kerneld, so the
# default PREFIX must be kept in sync with conf/systemd-kerneld.service.
PREFIX ?= /usr
BINDIR ?= $(PREFIX)/bin
LIBDIR ?= $(PREFIX)/lib
UNITDIR ?= $(LIBDIR)/systemd/system
CONFDIR ?= /etc/systemd
MANDIR ?= $(PREFIX)/share/man
LANGUAGES ?= zh_CN
DESTDIR ?=

.PHONY: all build setup clean install man-pages

all: build

build: $(ZIG)
	# DESTDIR is handled by the install target; keep zig build out of it.
	env -u DESTDIR $(ZIG) build -Doptimize=$(OPTIMIZE)

$(ZIG):
	@echo "error: pinned Zig toolchain not found at $(ZIG)" >&2
	@echo "       run 'make setup' first" >&2
	@exit 1

setup:
	./setup-zig.sh

clean:
	rm -rf zig-out .zig-cache
	$(MAKE) -C man clean

man-pages:
	$(MAKE) -C man install DESTDIR=$(DESTDIR) MANDIR=$(MANDIR) LANGUAGES="$(LANGUAGES)"

install: build man-pages
	install -Dm755 zig-out/bin/systemd-kerneld $(DESTDIR)$(LIBDIR)/systemd/systemd-kerneld
	install -Dm755 zig-out/bin/kernelctl $(DESTDIR)$(BINDIR)/kernelctl
	install -Dm644 conf/systemd-kerneld.service $(DESTDIR)$(UNITDIR)/systemd-kerneld.service
	install -Dm644 conf/systemd-kerneld.socket $(DESTDIR)$(UNITDIR)/systemd-kerneld.socket
	install -Dm644 conf/kerneld.conf $(DESTDIR)$(CONFDIR)/kerneld.conf
