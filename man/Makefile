# Build and install the systemd-kerneld manual pages.
#
# The sources are DocBook XML, matching the systemd manual format. English
# pages live in this directory; translated pages live in per-locale
# subdirectories such as zh_CN/. The DocBook manpages stylesheet is resolved
# through the local XML catalog, so the build does not need network access.

PREFIX ?= /usr
MANDIR ?= $(PREFIX)/share/man
DESTDIR ?=

XSLTPROC ?= xsltproc
XSLTPROC_FLAGS ?= --nonet \
	--xinclude \
	--maxdepth 9000 \
	--stringparam man.output.quietly 1 \
	--stringparam man.hyphenate.computer.inlines 0 \
	--stringparam funcsynopsis.style ansi \
	--stringparam man.authors.section.enabled 0 \
	--stringparam man.copyright.section.enabled 0 \
	--stringparam kerneld.version 0.1.0

BUILDDIR ?= build
PAGES = kernelctl.1 systemd-kerneld.8 kerneld.conf.5
ALIASES = systemd-kerneld.service.8 systemd-kerneld.socket.8 kerneld.conf.d.5
LANGUAGES ?= zh_CN
LOCALIZED_PAGES = $(foreach lang,$(LANGUAGES),$(addprefix $(BUILDDIR)/$(lang)/,$(PAGES)))
LOCALIZED_ALIASES = $(foreach lang,$(LANGUAGES),$(addprefix $(BUILDDIR)/$(lang)/,$(ALIASES)))

.PHONY: all clean install uninstall

all: $(addprefix $(BUILDDIR)/,$(PAGES)) $(addprefix $(BUILDDIR)/,$(ALIASES)) \
     $(LOCALIZED_PAGES) $(LOCALIZED_ALIASES)

$(BUILDDIR)/%: %.xml custom-man.xsl
	@mkdir -p $(dir $@)
	$(XSLTPROC) -o $@ $(XSLTPROC_FLAGS) custom-man.xsl $<

$(BUILDDIR)/systemd-kerneld.service.8: $(BUILDDIR)/systemd-kerneld.8
	@printf '.so systemd-kerneld.8\n' > $@

$(BUILDDIR)/systemd-kerneld.socket.8: $(BUILDDIR)/systemd-kerneld.8
	@printf '.so systemd-kerneld.8\n' > $@

$(BUILDDIR)/kerneld.conf.d.5: $(BUILDDIR)/kerneld.conf.5
	@printf '.so kerneld.conf.5\n' > $@

$(BUILDDIR)/%/systemd-kerneld.service.8: $(BUILDDIR)/%/systemd-kerneld.8
	@printf '.so systemd-kerneld.8\n' > $@

$(BUILDDIR)/%/systemd-kerneld.socket.8: $(BUILDDIR)/%/systemd-kerneld.8
	@printf '.so systemd-kerneld.8\n' > $@

$(BUILDDIR)/%/kerneld.conf.d.5: $(BUILDDIR)/%/kerneld.conf.5
	@printf '.so kerneld.conf.5\n' > $@

install: all
	@for page in $(PAGES) $(ALIASES); do \
		section=$${page##*.}; \
		install -Dm644 "$(BUILDDIR)/$$page" \
			"$(DESTDIR)$(MANDIR)/man$$section/$$page"; \
	done
	@for lang in $(LANGUAGES); do \
		for page in $(PAGES) $(ALIASES); do \
			section=$${page##*.}; \
			install -Dm644 "$(BUILDDIR)/$$lang/$$page" \
				"$(DESTDIR)$(MANDIR)/$$lang/man$$section/$$page"; \
		done; \
	done

uninstall:
	@for page in $(PAGES) $(ALIASES); do \
		section=$${page##*.}; \
		rm -f "$(DESTDIR)$(MANDIR)/man$$section/$$page"; \
	done
	@for lang in $(LANGUAGES); do \
		for page in $(PAGES) $(ALIASES); do \
			section=$${page##*.}; \
			rm -f "$(DESTDIR)$(MANDIR)/$$lang/man$$section/$$page"; \
		done; \
	done

clean:
	rm -rf $(BUILDDIR)
