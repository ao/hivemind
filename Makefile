# hivemind Makefile. Every build is static: CGO_ENABLED=0, -trimpath.

BINARY  := hivemind
PKG     := ./cmd/hivemind
VERSION ?= $(shell git describe --tags --always --dirty 2>/dev/null || echo dev)
COMMIT  := $(shell git rev-parse --short=12 HEAD 2>/dev/null || echo unknown)
LDFLAGS := -s -w -X main.version=$(VERSION) -X main.commit=$(COMMIT)
GOBUILD := CGO_ENABLED=0 go build -trimpath -ldflags "$(LDFLAGS)"

# The six release platforms: the node runs on Linux; the other platforms get the client CLI.
PLATFORMS := linux/amd64 linux/arm64 darwin/amd64 darwin/arm64 windows/amd64 windows/arm64

# staticcheck is pinned, so a new check does not turn the build red without a
# change here. CI runs the same version through make lint.
STATICCHECK := honnef.co/go/tools/cmd/staticcheck@2026.2.2

.PHONY: all build build-all smoke test test-race lint vet fmt fmt-check fuzz check docs quickstart-check clean help

all: vet test build

build:
	@mkdir -p bin
	$(GOBUILD) -o bin/$(BINARY) $(PKG)

# Cross-compile all six release binaries into dist/, named as the release names them.
build-all:
	@mkdir -p dist
	@for p in $(PLATFORMS); do \
		os=$${p%/*}; arch=$${p#*/}; ext=""; \
		[ "$$os" = windows ] && ext=.exe; \
		GOOS=$$os GOARCH=$$arch $(GOBUILD) -o dist/$(BINARY)-$$os-$$arch$$ext $(PKG) || exit 1; \
	done

# Run the version and help commands from an empty directory, as a user would.
smoke: build
	@d=$$(mktemp -d) && cd "$$d" && "$(CURDIR)/bin/$(BINARY)" version && "$(CURDIR)/bin/$(BINARY)" --help >/dev/null && rm -rf "$$d"

# The inner loop: vet, and the unit tests without the race detector, with
# -short (the 60 s concurrency test runs for 5 s, and the crash test that
# starts child processes is skipped). Packages that did not change since
# their last pass are not run again; go test says "(cached)".
test: vet
	go test -short ./...

# The unit tests as CI runs them: every test, in full, with the race detector.
test-race:
	go test -race -count=1 ./...

vet:
	go vet ./...

# gofmt and staticcheck, as CI runs them.
lint: fmt-check
	go run $(STATICCHECK) ./...

fmt:
	gofmt -l -w .

# gofmt -l prints the files that are not formatted, and exits 0 either way.
fmt-check:
	@out=$$(gofmt -l .); if [ -n "$$out" ]; then echo "not gofmt'ed:"; echo "$$out"; exit 1; fi

# Every fuzz target for FUZZTIME (60s) each, as CI runs them;
# FUZZTIME=10s FUZZ_JOBS=4 make fuzz is a quick pass. See scripts/fuzz.sh.
fuzz:
	./scripts/fuzz.sh

# Before a push: what CI's unit, lint and build jobs check, without Docker.
# The Docker suites are scripts of their own; see the README.
check: lint vet test-race build-all smoke

# Regenerate docs/cli.md from the command definitions. TestCLIDocIsCurrent
# fails until the regenerated file is committed.
docs:
	go run ./cmd/hivemind gen-docs > docs/cli.md.tmp && mv docs/cli.md.tmp docs/cli.md

# Run the quick start from the README against a one-node cluster in Docker-in-Docker.
quickstart-check:
	./scripts/quickstart-check.sh

clean:
	rm -rf bin dist

help:
	@echo "build      build bin/hivemind for this machine"
	@echo "build-all  cross-compile the six release binaries into dist/"
	@echo "smoke      run version and --help from an empty directory"
	@echo "test       go vet, then go test -short ./... (the inner loop)"
	@echo "test-race  go test -race -count=1 ./... (every unit test, as CI runs them)"
	@echo "lint       gofmt and staticcheck, as CI runs them"
	@echo "check      lint, vet, test-race, build-all and smoke: CI's checks that need no Docker"
	@echo "fuzz       every fuzz target for FUZZTIME (60s) each (scripts/fuzz.sh)"
	@echo "vet        go vet ./..."
	@echo "fmt        gofmt -w ."
	@echo "docs       regenerate docs/cli.md from the command definitions"
	@echo "quickstart-check  run the README quick start against a node in Docker (needs Docker)"
	@echo "clean      remove bin/ and dist/"
