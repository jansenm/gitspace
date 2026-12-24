SHELL = /bin/sh
.SUFFIXES:

# Identify this Makefile for the help target (frozen before Makefile.local).
THIS_MAKEFILE := $(lastword $(MAKEFILE_LIST))

# Defaults users can override from the command line or Makefile.local.
MIX             ?= mix
BURRITO_TARGET  ?= linux_x86_64
PREFIX          ?= $(HOME)/.local
BINDIR          ?= $(PREFIX)/bin
MANPREFIX       ?= $(PREFIX)/share/man
MANDIR          ?= $(MANPREFIX)/man1
XDG_DATA_HOME   ?= $(HOME)/.local/share
BURRITO_CACHE   ?= $(XDG_DATA_HOME)/.burrito

# Benchmark inputs. Leave BENCH_REPO empty for the synthetic fixture.
BENCH_REPO      ?=
BENCH_WORKTREES ?= 2
BENCH_DIR       ?=

# Build metadata embedded in releases.
BUILD_COMMIT    := $(shell git rev-parse --short=12 HEAD 2>/dev/null || echo unknown)
BUILD_BRANCH    := $(shell git symbolic-ref --short -q HEAD 2>/dev/null || echo detached)
BUILD_TIME      := $(shell date -u +%Y-%m-%dT%H:%M:%SZ)
BUILD_INFO      := priv/build_info.json

# Arguments for `make run`.
ARGS            ?=

# Local, unversioned overrides.
-include Makefile.local

# Command-line variables are exported to recipes by default. Zig honours
# DESTDIR/PREFIX and would install the Burrito wrapper outside zig-out/bin,
# which makes Burrito's copy step fail. Make still expands $(DESTDIR) and
# $(PREFIX) in recipes, so install/uninstall keep working.
unexport DESTDIR
unexport PREFIX
unexport BINDIR
unexport MANPREFIX
unexport MANDIR
unexport XDG_DATA_HOME
unexport BURRITO_CACHE

# Fixed values; not meant to be overridden.
INSTALL         := install
INSTALL_DIR     := $(INSTALL) -d
INSTALL_PROGRAM := $(INSTALL) -m 0755
INSTALL_DATA    := $(INSTALL) -m 0644
LN_S            := ln -s
BINARY          := burrito_out/gitspace_$(BURRITO_TARGET)
MANPAGE         := man/gitspace.1

ifndef VERBOSE
.SILENT:
endif

.PHONY: all build compile deps test test-fast check cover format format-check lint ci man bench bench-cli build-info burrito run
.PHONY: install install-man uninstall ensure-build clean mostlyclean distclean maintainer-clean help

##
## BUILD
## -----

## all                 » default target: build the standalone binary
all: build

## deps                » fetch Hex dependencies
deps:
	$(MIX) deps.get

## compile             » compile with warnings as errors (dev/test)
compile: deps
	$(MIX) compile --warnings-as-errors

## build               » build the standalone binary (prod release; does not clean first)
build: deps build-info
	BURRITO_TARGET=$(BURRITO_TARGET) MIX_ENV=prod $(MIX) release --overwrite

## build-info          » write release build metadata
build-info:
	@mkdir -p priv
	@printf '{"branch":"%s","commit":"%s","built_at":"%s"}\n' '$(BUILD_BRANCH)' '$(BUILD_COMMIT)' '$(BUILD_TIME)' > $(BUILD_INFO)

## burrito             » alias for build (standalone binary)
burrito: build

##
## TEST AND QUALITY
## ----------------

## test                » run the full test suite (including slow/integration tests)
test: compile
	$(MIX) test

## test-fast           » run the fast unit suite (exclude slow/integration tags)
test-fast: compile
	$(MIX) test --exclude slow --exclude integration

## check               » GNU alias for the test suite
check: test

## cover               » test suite with line coverage threshold (70%)
cover:
	$(MIX) test --cover

## format              » format the source
format:
	$(MIX) format

## format-check        » verify formatting without changing files
format-check:
	$(MIX) format --check-formatted

## lint                » formatting plus warnings-as-errors
lint: format-check compile

## ci                  » what CI runs: lint, tests with coverage, manpage check
ci: lint
	$(MAKE) cover
	$(MAKE) man

##
## RUNNING
## -------

## bench               » run benchmarks (BENCH_REPO=, BENCH_WORKTREES=, BENCH_DIR=)
bench:
	@if [ -n "$(BENCH_REPO)" ]; then \
		export GITSPACE_BENCH_REPO="$(BENCH_REPO)"; \
		export GITSPACE_BENCH_WORKTREES="$(BENCH_WORKTREES)"; \
		if [ -n "$(BENCH_DIR)" ]; then export GITSPACE_BENCH_DIR="$(BENCH_DIR)"; fi; \
		$(MIX) run bench/bench.exs; \
	else \
		$(MIX) run bench/bench.exs; \
	fi

## bench-cli           » run in-process CLI and completion-cache overhead benchmark
bench-cli:
	$(MIX) run bench/bench_cli.exs

## man                 » lint and render the manpage
man:
	@if command -v mandoc >/dev/null 2>&1; then \
		mandoc -Tlint $(MANPAGE); \
	elif command -v groff >/dev/null 2>&1; then \
		groff -man -Tutf8 $(MANPAGE) >/dev/null; \
	else \
		echo "skip manpage check: neither mandoc nor groff is installed"; \
	fi

## run                 » run the dev CLI (ARGS="doctor")
run:
	$(MIX) run -e 'Gitspace.CLI.main(System.argv())' -- $(ARGS)

##
## INSTALL
## -------

## ensure-build        » build the standalone binary when it is missing or stale
ensure-build:
	@if [ ! -x "$(BINARY)" ] || \
	    [ -n "$$(find lib priv mix.exs mix.lock -type f -newer "$(BINARY)" -print -quit 2>/dev/null)" ]; then \
		printf 'standalone binary missing or stale; running make build\n'; \
		$(MAKE) build; \
	fi

## install             » install binary, gsp alias and manpage under $(PREFIX) (default $HOME/.local)
install: ensure-build man
	@set -e; \
	$(INSTALL_DIR) "$(DESTDIR)$(BINDIR)"; \
	$(INSTALL_PROGRAM) "$(BINARY)" "$(DESTDIR)$(BINDIR)/.gitspace.new"; \
	mv -f "$(DESTDIR)$(BINDIR)/.gitspace.new" "$(DESTDIR)$(BINDIR)/gitspace"; \
	$(LN_S) -f gitspace "$(DESTDIR)$(BINDIR)/gsp"; \
	$(INSTALL_DIR) "$(DESTDIR)$(MANDIR)"; \
	$(INSTALL_DATA) "$(MANPAGE)" "$(DESTDIR)$(MANDIR)/gitspace.1"; \
	if [ -z "$(DESTDIR)" ]; then \
		sh scripts/burrito-cache.sh auto "$(BINDIR)/gitspace" "$(BURRITO_CACHE)" "$(XDG_DATA_HOME)"; \
	else \
		printf 'staged install (DESTDIR set); skipping Burrito payload cache refresh\n'; \
	fi

## install-man         » install only the manpage
install-man: man
	$(INSTALL_DIR) $(DESTDIR)$(MANDIR)
	$(INSTALL_DATA) $(MANPAGE) $(DESTDIR)$(MANDIR)/gitspace.1

## uninstall           » remove installed binary, alias, manpage and Burrito payload cache
uninstall:
	@if [ -z "$(DESTDIR)" ]; then \
		sh scripts/burrito-cache.sh auto "$(BINDIR)/gitspace" "$(BURRITO_CACHE)" "$(XDG_DATA_HOME)"; \
	else \
		printf 'staged uninstall (DESTDIR set); skipping Burrito payload cache cleanup\n'; \
	fi
	rm -f "$(DESTDIR)$(BINDIR)/gitspace" "$(DESTDIR)$(BINDIR)/gsp"
	rm -f "$(DESTDIR)$(MANDIR)/gitspace.1"

##
## CLEANING
## --------

## clean               » remove all build results (compiled artifacts, standalone binary, coverage/docs)
clean: mostlyclean
	rm -rf burrito_out cover docs/build doc
	rm -f $(BUILD_INFO)

## mostlyclean         » remove compiled project artifacts
mostlyclean:
	rm -rf _build

## distclean           » alias for clean
distclean: clean

## maintainer-clean    » remove build results and fetched dependencies
maintainer-clean: clean
	rm -rf deps

##
## MISC
## ----

## help                » show this help message
help:
	@sed -n -e "s/^## \?\\(.*\\)/\\1/p" "$(THIS_MAKEFILE)"
