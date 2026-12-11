SHELL := /usr/bin/env bash
.DEFAULT_GOAL := help

# ──────────────────────────────────────────────────────────────────────────────
#  Colours
# ──────────────────────────────────────────────────────────────────────────────
RED    := \033[0;31m
GREEN  := \033[0;32m
YELLOW := \033[0;33m
CYAN   := \033[0;36m
BOLD   := \033[1m
NC     := \033[0m

INFO := printf "$(CYAN)› %s$(NC)\n"
OK   := printf "$(GREEN)✓$(NC) %s\n"

GO_PKG  := ./cmd/differ-sidecar
GO_BIN  := bin/differ-sidecar
# stamped into protocol.Binary so the hello handshake reports a real version,
# not "dev"; falls back to "dev" outside a git checkout
GO_VERSION := $(shell git describe --tags --always --match 'v*' 2>/dev/null | sed 's/^v//' || echo dev)
GO_LDFLAGS := -X github.com/undont/differ.nvim/internal/protocol.Binary=$(GO_VERSION)

# pinned lua-language-server: its diagnostics shift between releases (a version bump
# alone can turn a clean tree red), so the version is fixed here and fetched into
# .tools rather than taken from PATH/Mason. bump deliberately
LUALS_VERSION := 3.18.2
LUALS_DIR     := .tools/lua-language-server-$(LUALS_VERSION)
LUALS_BIN     := $(LUALS_DIR)/bin/lua-language-server

# fetched into .tools rather than taken from PATH so they can't drift
PANVIMDOC_VERSION := v4.0.1
PANVIMDOC_DIR     := .tools/panvimdoc-$(PANVIMDOC_VERSION:v%=%)
PANVIMDOC_BIN     := $(PANVIMDOC_DIR)/panvimdoc.sh
PANDOC_VERSION    := 3.10.1
PANDOC_DIR        := .tools/pandoc-$(PANDOC_VERSION)
PANDOC_BIN        := $(PANDOC_DIR)/bin/pandoc

GOLANGCI_VERSION := 2.14.0
GOLANGCI_DIR     := .tools/golangci-lint-$(GOLANGCI_VERSION)
GOLANGCI_BIN     := $(GOLANGCI_DIR)/golangci-lint

STYLUA_VERSION := 2.5.2
STYLUA_DIR     := .tools/stylua-$(STYLUA_VERSION)
STYLUA_BIN     := $(STYLUA_DIR)/stylua

LUACHECK_VERSION := 1.2.0
LUACHECK_DIR     := .tools/luacheck-$(LUACHECK_VERSION)
LUACHECK_BIN     := $(LUACHECK_DIR)/bin/luacheck

.PHONY: help \
	lua-test lua-test-unit lua-test-nvim lua-fuzz lua-lint lua-luacheck lua-git-fallback-lint lua-typecheck lua-fmt lua-fmt-check \
	sidecar-hash sidecar-dist go-build demo-build go-test go-vet go-lint go-fmt go-fmt-check gql-validate \
	test lint fmt fmt-check check clean \
	vimdoc \
	demo demo-fixtures

# ──────────────────────────────────────────────────────────────────────────────
##@ Lua
# ──────────────────────────────────────────────────────────────────────────────

lua-test: lua-test-unit lua-test-nvim ## Run both Lua suites (unit + headless-nvim)

lua-test-unit: ## Run pure-Lua unit tests only (fast, no Neovim runtime)
	@$(INFO) "Running unit tests"
	@busted --run unit

# go-build first: sidecar_spec drives the real binary, and skipped itself when it was absent
lua-test-nvim: go-build ## Run headless-nvim tests (needs nlua on PATH)
	@$(INFO) "Running headless-nvim tests"
	@eval $$(luarocks --lua-version=5.1 path) && nvim -l test/run-nvim.lua

SEED   ?= 1
COUNT  ?= 2000
CMP    ?=
DETAIL ?=

lua-fuzz: ## Fuzz visual s/u/X over random triples (SEED=, COUNT=, CMP=<rev> to compare against lua/ there, DETAIL=1 for the breakdown)
	@$(INFO) "Fuzzing staging$(if $(CMP), against $(CMP))"
	@nvim --clean -l test/fuzz/run.lua $(if $(CMP),--cmp=$(CMP)) $(if $(DETAIL),--detail) $(SEED) $(COUNT)

lua-lint: lua-luacheck lua-git-fallback-lint lua-fmt-check ## Luacheck + git fallback grep + stylua --check on Lua sources

# a git(...) or git_raw(...) call, one-line or multi-line, whose closing paren is
# followed by `or ""`. parens inside string literals are counted too
lua-git-fallback-lint: ## Refuse a git call whose failure reads as empty output
	@$(INFO) "Checking for silent git fallbacks"
	@out=$$(awk ' \
		function after_close(s,    i, c) { \
			for (i = 1; i <= length(s); i++) { \
				c = substr(s, i, 1); \
				if (c == "(") depth++; \
				else if (c == ")" && --depth == 0) return substr(s, i + 1); \
			} \
			return ""; \
		} \
		FNR == 1 { depth = 0 } \
		{ \
			if (depth > 0) tail = after_close($$0); \
			else if (match($$0, /(^|[^A-Za-z0-9_])git(_raw)?\(/)) { \
				start = FILENAME ":" FNR ": " $$0; \
				tail = after_close(substr($$0, RSTART + RLENGTH - 1)); \
			} else next; \
			if (depth == 0 && tail ~ /^[ \t]*or[ \t]+""/) print start; \
		} \
	' $$(find lua -name '*.lua' | sort)); \
	if [ -n "$$out" ]; then \
		printf '%s\n' "$$out"; \
		printf "$(RED)a failed git call reads as clean: use git_or_empty(..., why) or handle the error$(NC)\n"; \
		exit 1; \
	fi
	@$(OK) "No silent git fallbacks"

lua-luacheck: $(LUACHECK_BIN) ## Luacheck over lua/
	@$(INFO) "Linting Lua (luacheck $(LUACHECK_VERSION))"
	@$(LUACHECK_BIN) lua
	@$(OK) "Luacheck clean"

lua-fmt: $(STYLUA_BIN) ## Format Lua sources with stylua
	@$(STYLUA_BIN) lua plugin test
	@$(OK) "Lua formatted"

lua-fmt-check: $(STYLUA_BIN) ## Verify Lua formatting without writing
	@$(INFO) "Checking Lua formatting (stylua $(STYLUA_VERSION))"
	@$(STYLUA_BIN) --check lua plugin test
	@$(OK) "Lua formatting clean"

# checks lua/ only; test specs deliberately pass invalid inputs. lua_ls config
# discovery is path-sensitive, so point at the repo-root .luarc.json explicitly
lua-typecheck: $(LUALS_BIN) ## Type-check Lua with pinned lua_ls
	@$(INFO) "Type-checking Lua (lua_ls $(LUALS_VERSION))"
	@$(LUALS_BIN) --check lua --configpath=$(CURDIR)/.luarc.json --checklevel=Warning --logpath=.tools/luals-report
	@$(OK) "Lua type-check clean"

# fetch the pinned lua_ls into .tools on first use; the whole tree is gitignored
$(LUALS_BIN):
	@$(INFO) "Fetching lua-language-server $(LUALS_VERSION)"
	@mkdir -p $(LUALS_DIR)
	@os=$$(uname -s | tr 'A-Z' 'a-z'); \
	arch=$$(uname -m); \
	case "$$arch" in x86_64) arch=x64;; aarch64|arm64) arch=arm64;; esac; \
	case "$$os" in darwin|linux) ;; *) printf "$(RED)unsupported OS: $$os$(NC)\n"; exit 1;; esac; \
	url="https://github.com/LuaLS/lua-language-server/releases/download/$(LUALS_VERSION)/lua-language-server-$(LUALS_VERSION)-$$os-$$arch.tar.gz"; \
	curl -fsSL "$$url" | tar -xz -C $(LUALS_DIR) && $(OK) "Installed lua_ls $(LUALS_VERSION)"

$(STYLUA_BIN):
	@$(INFO) "Fetching stylua $(STYLUA_VERSION)"
	@mkdir -p $(STYLUA_DIR)
	@os=$$(uname -s | tr 'A-Z' 'a-z'); \
	arch=$$(uname -m); \
	case "$$os" in darwin) os=macos;; linux) ;; *) printf "$(RED)unsupported OS: $$os$(NC)\n"; exit 1;; esac; \
	case "$$arch" in x86_64) arch=x86_64;; aarch64|arm64) arch=aarch64;; esac; \
	url="https://github.com/JohnnyMorganz/StyLua/releases/download/v$(STYLUA_VERSION)/stylua-$$os-$$arch.zip"; \
	tmp=$$(mktemp -d); \
	curl -fsSL -o "$$tmp/stylua.zip" "$$url" && unzip -qj -d $(STYLUA_DIR) "$$tmp/stylua.zip"; \
	rm -rf "$$tmp"; \
	test -x $(STYLUA_BIN) || { printf "$(RED)stylua missing from the archive$(NC)\n"; exit 1; }
	@$(OK) "Installed stylua $(STYLUA_VERSION)"

# luacheck ships as a rock, so it pins into its own luarocks tree rather than an archive.
# the interpreter is half the pin: 1.2.0 does not run on lua 5.5, and 5.1 is what the
# rest of the suite uses
$(LUACHECK_BIN):
	@$(INFO) "Fetching luacheck $(LUACHECK_VERSION)"
	@luarocks install --tree $(LUACHECK_DIR) --lua-version 5.1 luacheck $(LUACHECK_VERSION) >/dev/null
	@test -x $(LUACHECK_BIN) || { printf "$(RED)luacheck missing from $(LUACHECK_DIR)$(NC)\n"; exit 1; }
	@$(OK) "Installed luacheck $(LUACHECK_VERSION)"

# ──────────────────────────────────────────────────────────────────────────────
##@ Go sidecar
# ──────────────────────────────────────────────────────────────────────────────

SIDECAR_HASH_FILE := lua/differ/sidecar/hash.lua

# names the sidecar-<hash> release the plugin downloads, so it covers what goes into the
# binary and nothing else. per-file digests put path and content both in; LC_ALL=C pins
# the sort so macos and linux agree. go.sum is absent while the module has no dependencies.
# the file is rewritten only when the hash moves
sidecar-hash:
	@set -eo pipefail; \
	sha="sha256sum"; command -v sha256sum >/dev/null 2>&1 || sha="shasum -a 256"; \
	hash=$$(find $(wildcard go.mod go.sum) cmd internal -type f ! -name '*_test.go' ! -path '*/testdata/*' -print0 \
		| LC_ALL=C sort -z | xargs -0 $$sha | $$sha | cut -c1-16); \
	test -n "$$hash"; \
	new=$$(printf -- '-- generated by `make sidecar-hash`; do not edit\nreturn "%s"' "$$hash"); \
	if [ "$$(cat $(SIDECAR_HASH_FILE) 2>/dev/null)" != "$$new" ]; then \
		printf '%s\n' "$$new" > $(SIDECAR_HASH_FILE); \
		$(OK) "$(SIDECAR_HASH_FILE) updated ($$hash)"; \
	fi

go-build: sidecar-hash ## Build the differ-sidecar binary into bin/
	@$(INFO) "Building $(GO_BIN) ($(GO_VERSION))"
	@CGO_ENABLED=0 go build -ldflags "$(GO_LDFLAGS)" -o $(GO_BIN) $(GO_PKG)
	@$(OK) "Built $(GO_BIN)"

SIDECAR_DIST      := dist
SIDECAR_PLATFORMS := linux/amd64 linux/arm64 darwin/amd64 darwin/arm64

# the sidecar-<hash> release assets, stamped with the hash so the hello handshake names
# the release it came from. sidecar.yml uploads this directory as is
sidecar-dist: sidecar-hash ## Cross-compile the release binaries + checksums.txt into dist/
	@set -eo pipefail; \
	hash=$$(sed -n 's/^return "\(.*\)"$$/\1/p' $(SIDECAR_HASH_FILE)); \
	test -n "$$hash"; \
	rm -rf $(SIDECAR_DIST) && mkdir -p $(SIDECAR_DIST); \
	for platform in $(SIDECAR_PLATFORMS); do \
		os=$${platform%/*}; arch=$${platform#*/}; \
		$(INFO) "Building differ-sidecar-$$os-$$arch ($$hash)"; \
		CGO_ENABLED=0 GOOS=$$os GOARCH=$$arch go build -trimpath \
			-ldflags "-X github.com/undont/differ.nvim/internal/protocol.Binary=$$hash" \
			-o $(SIDECAR_DIST)/differ-sidecar-$$os-$$arch $(GO_PKG); \
	done; \
	sha="sha256sum"; command -v sha256sum >/dev/null 2>&1 || sha="shasum -a 256"; \
	(cd $(SIDECAR_DIST) && $$sha differ-sidecar-* > checksums.txt)
	@$(OK) "Built $(SIDECAR_DIST)/"

# the demo's fixture sidecar compiles against internal/github, so a type change there can
# break it. `./...` never expands into a dot-directory, so it needs the explicit path
demo-build: ## Type-check the demo fixture sidecar (.demo is invisible to ./...)
	@go build -o /dev/null ./.demo/fake-sidecar
	@$(OK) "Demo fixture sidecar builds"

go-test: ## Run Go tests with the race detector
	@go test -race ./...

go-vet: ## Run go vet over the module
	@go vet ./...

# out of `check`: it needs network and an authenticated gh
gql-validate: ## Post every graphql document to github's live schema
	@$(INFO) "Validating GraphQL documents against the live schema"
	@DIFFER_GRAPHQL_VALIDATE=1 go test -count=1 -run TestDocumentsValidateAgainstLiveSchema ./internal/github/

go-lint: $(GOLANGCI_BIN) ## Run golangci-lint over the module
	@$(INFO) "Linting Go (golangci-lint $(GOLANGCI_VERSION))"
	@$(GOLANGCI_BIN) run ./...
	@$(OK) "Go lint clean"

$(GOLANGCI_BIN):
	@$(INFO) "Fetching golangci-lint $(GOLANGCI_VERSION)"
	@mkdir -p $(GOLANGCI_DIR)
	@os=$$(uname -s | tr 'A-Z' 'a-z'); \
	arch=$$(uname -m); \
	case "$$arch" in x86_64) arch=amd64;; aarch64|arm64) arch=arm64;; esac; \
	case "$$os" in darwin|linux) ;; *) printf "$(RED)unsupported OS: $$os$(NC)\n"; exit 1;; esac; \
	url="https://github.com/golangci/golangci-lint/releases/download/v$(GOLANGCI_VERSION)/golangci-lint-$(GOLANGCI_VERSION)-$$os-$$arch.tar.gz"; \
	curl -fsSL "$$url" | tar -xz --strip-components=1 -C $(GOLANGCI_DIR); \
	test -x $(GOLANGCI_BIN) || { printf "$(RED)golangci-lint missing from the archive$(NC)\n"; exit 1; }
	@$(OK) "Installed golangci-lint $(GOLANGCI_VERSION)"

go-fmt: ## Format Go sources with gofmt
	@gofmt -w cmd internal .demo
	@$(OK) "Go formatted"

go-fmt-check: ## Verify Go formatting without writing
	@out=$$(gofmt -l cmd internal .demo); \
	if [ -n "$$out" ]; then \
		printf "$(RED)gofmt needed:$(NC)\n%s\n" "$$out"; \
		exit 1; \
	fi

# ──────────────────────────────────────────────────────────────────────────────
##@ Docs
# ──────────────────────────────────────────────────────────────────────────────

vimdoc: $(PANVIMDOC_BIN) $(PANDOC_BIN) ## Regenerate doc/*.txt from the markdown sources
	@$(INFO) "Generating doc/*.txt (panvimdoc $(PANVIMDOC_VERSION), pandoc $(PANDOC_VERSION))"
	@# LC_ALL=C keeps the nbsp pandoc puts after "e.g." intact: the writer wraps with
	@# lua patterns, and %s is locale-dependent, so bsd libc in a utf-8 locale counts
	@# 0xa0 as space and splits it into u+fffd. --description replaces the header's
	@# daily "Last change" stamp, and GITHUB_ACTIONS is cleared because panvimdoc.sh
	@# hardcodes /scripts when it's set, over --scripts-dir. output prints on failure.
	@# panvimdoc.sh calls `pandoc` by name, so the pinned one leads on PATH: pandoc's
	@# output differs between releases, and a brew upgrade would otherwise decide it
	@set -e; for pair in "differ:README.md" "differ-recipes:RECIPES.md" "differ-troubleshooting:TROUBLESHOOTING.md"; do \
		name=$${pair%%:*}; input=$${pair#*:}; \
		out=$$(PATH="$(CURDIR)/$(PANDOC_DIR)/bin:$$PATH" LC_ALL=C GITHUB_ACTIONS=false bash $(PANVIMDOC_BIN) \
			--scripts-dir "$(PANVIMDOC_DIR)/scripts" \
			--project-name "$$name" \
			--input-file "$$input" \
			--description "For Neovim >= 0.12" \
			--toc true \
			--demojify true \
			--dedup-subheadings true \
			--shift-heading-level-by -1 2>&1) || { printf '%s\n' "$$out"; exit 1; }; \
		$(OK) "doc/$$name.txt regenerated"; \
	done
	@# doc/tags is gitignored and lazy only generates helptags for plugins it installed,
	@# never for a `dir` dev checkout, so :help differ breaks in-tree without this. skipped
	@# where there's no nvim (ci runs pandoc only), and invisible to ci's differ.txt diff
	@if command -v nvim >/dev/null 2>&1; then \
		nvim --headless -c "helptags doc" -c "qa!" >/dev/null 2>&1; \
		$(OK) "doc/tags regenerated"; \
	fi

# fetch the pinned panvimdoc into .tools on first use; the whole tree is gitignored
$(PANVIMDOC_BIN):
	@$(INFO) "Fetching panvimdoc $(PANVIMDOC_VERSION)"
	@mkdir -p .tools
	@curl -fsSL "https://github.com/kdheepak/panvimdoc/archive/refs/tags/$(PANVIMDOC_VERSION).tar.gz" \
		| tar -xz -C .tools && $(OK) "Installed panvimdoc $(PANVIMDOC_VERSION)"

# pandoc ships a zip on macos and a tarball on linux, and spells the architecture
# differently in each, so this can't follow stylua's one-liner shape
$(PANDOC_BIN):
	@$(INFO) "Fetching pandoc $(PANDOC_VERSION)"
	@mkdir -p .tools
	@os=$$(uname -s | tr 'A-Z' 'a-z'); \
	arch=$$(uname -m); \
	tmp=$$(mktemp -d); \
	base="https://github.com/jgm/pandoc/releases/download/$(PANDOC_VERSION)"; \
	case "$$os" in \
		darwin) \
			case "$$arch" in aarch64|arm64) arch=arm64;; *) arch=x86_64;; esac; \
			curl -fsSL -o "$$tmp/p.zip" "$$base/pandoc-$(PANDOC_VERSION)-$$arch-macOS.zip" \
				&& unzip -q -d "$$tmp" "$$tmp/p.zip";; \
		linux) \
			case "$$arch" in aarch64|arm64) arch=arm64;; *) arch=amd64;; esac; \
			curl -fsSL "$$base/pandoc-$(PANDOC_VERSION)-linux-$$arch.tar.gz" \
				| tar -xz -C "$$tmp";; \
		*) printf "$(RED)unsupported OS: $$os$(NC)\n"; exit 1;; \
	esac; \
	src=$$(find "$$tmp" -type f -name pandoc -perm -u+x | head -1); \
	test -n "$$src" || { printf "$(RED)pandoc missing from the archive$(NC)\n"; rm -rf "$$tmp"; exit 1; }; \
	mkdir -p $(PANDOC_DIR)/bin && cp "$$src" $(PANDOC_BIN); \
	rm -rf "$$tmp"
	@$(OK) "Installed pandoc $(PANDOC_VERSION)"

# ──────────────────────────────────────────────────────────────────────────────
##@ Aggregate
# ──────────────────────────────────────────────────────────────────────────────

test: lua-test go-test ## Run every test suite (Lua + Go)

lint: lua-lint go-lint ## Lint the whole codebase (Lua + Go)

fmt: lua-fmt go-fmt ## Format the whole codebase (Lua + Go)

fmt-check: lua-fmt-check go-fmt-check ## Verify formatting across the codebase

check: sidecar-hash fmt-check lint lua-typecheck go-vet demo-build test ## Run the full quality gate

clean: ## Remove build artefacts
	@rm -rf bin differ-sidecar $(SIDECAR_DIST)
	@$(OK) "Cleaned"

# ──────────────────────────────────────────────────────────────────────────────
##@ Demo
# ──────────────────────────────────────────────────────────────────────────────

demo-fixtures: ## Build the throwaway git fixtures the demo records against
	@$(INFO) "Building demo fixtures"
	@bash .demo/setup.sh

demo: demo-fixtures ## Re-record .demo/demo.gif and .demo/demo.mp4 (needs vhs + ffmpeg)
	@$(INFO) "Recording demo (vhs)"
	@vhs .demo/demo.tape
	@$(OK) "Recorded .demo/demo.gif"

# ──────────────────────────────────────────────────────────────────────────────
##@ Meta
# ──────────────────────────────────────────────────────────────────────────────

help: ## Show this help message
	@cols=$$( { stty size </dev/tty; } 2>/dev/null | cut -d' ' -f2 ); \
	[ -n "$$cols" ] || cols=$$(tput cols 2>/dev/null); \
	case "$$cols" in ''|*[!0-9]*) cols=100;; esac; \
	[ "$$cols" -ge 40 ] || cols=100; \
	printf "\n  $(BOLD)differ.nvim$(NC) — make targets\n\n"; \
	awk -v width="$$cols" ' \
		function wrap(text, w, ind,    n, words, i, line, out, pad) { \
			pad = sprintf("%" ind "s", ""); \
			n = split(text, words, " "); line = ""; out = ""; \
			for (i = 1; i <= n; i++) { \
				if (line == "") line = words[i]; \
				else if (length(line) + 1 + length(words[i]) <= w - ind) line = line " " words[i]; \
				else { out = out line "\n" pad; line = words[i]; } \
			} \
			return out line; \
		} \
		/^##@ / { order[++cnt] = "S\t" substr($$0, 5); next } \
		/^[a-zA-Z_-]+:.*## / { \
			split($$0, a, /:.*## /); \
			order[++cnt] = "T\t" a[1] "\t" a[2]; \
			if (length(a[1]) > maxname) maxname = length(a[1]); \
		} \
		END { \
			ind = maxname + 5; \
			fmt = "  $(GREEN)%-" maxname "s$(NC)  %s\n"; \
			for (i = 1; i <= cnt; i++) { \
				split(order[i], p, "\t"); \
				if (p[1] == "S") printf "\n  $(YELLOW)%s$(NC)\n", p[2]; \
				else printf fmt, p[2], wrap(p[3], width, ind); \
			} \
			printf "\n"; \
		} \
	' $(MAKEFILE_LIST)
