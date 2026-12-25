.PHONY: build dist demo check check-fast lint typecheck-web test-go test-web test-e2e race check-binary bench bench-history blood-check blood-lint blood-test blood-build blood-bundle blood-clean

BLOOD ?= $(HOME)/.blood/bin/blood
BLOOD_TOOLCHAIN ?= 0.0.22
BLOOD_OUT ?= .tmp/blood
BLOOD_BIN := $(BLOOD_OUT)/ramen
BLOOD_APP ?= Ramen.app

STATICCHECK := go run honnef.co/go/tools/cmd/staticcheck@v0.8.2
VERSION ?= $(shell git describe --tags --always --dirty 2>/dev/null || echo dev)
LDFLAGS := -s -w -X main.version=$(VERSION)
MAX_BINARY_BYTES := 26214400

build:
	CGO_ENABLED=0 go build -trimpath -ldflags="$(LDFLAGS)" -o ramen ./cmd/ramen

dist:
	scripts/dist.sh $(VERSION)

# Records the demo and assembles it into .tmp/demo/ramen/demo (serve .tmp/demo).
demo:
	go run ./e2e/demo -out site/demo/fixture.json
	rm -rf .tmp/demo && site/demo/build.sh .tmp/demo/ramen/demo
	@echo "demo built: serve .tmp/demo and open /ramen/demo/"

check-fast: lint typecheck-web test-go test-web

check: check-fast race test-e2e check-binary

lint:
	@files=$$(gofmt -l .) || exit 1; \
	if [ -n "$$files" ]; then echo "Run gofmt on these files"; echo "$$files"; exit 1; fi
	sh -n install.sh
	sh -n scripts/dist.sh
	go mod tidy -diff
	go vet ./...
	$(STATICCHECK) ./...

typecheck-web:
	@test -x e2e/node_modules/.bin/tsc || { echo "Run 'npm --prefix e2e ci' first"; exit 1; }
	npm --prefix e2e run typecheck

test-go:
	go test ./...

test-web:
	node --test web/tests/*.test.mjs

test-e2e:
	@test -x e2e/node_modules/.bin/playwright || { echo "Run 'npm --prefix e2e ci && npx --prefix e2e playwright install chromium' first"; exit 1; }
	npm --prefix e2e test

race:
	go test -race ./...

check-binary:
	@tmp=$$(mktemp "$${TMPDIR:-/tmp}/ramen.XXXXXX"); \
	trap 'rm -f "$$tmp"' EXIT; \
	CGO_ENABLED=0 go build -trimpath -ldflags="$(LDFLAGS)" -o "$$tmp" ./cmd/ramen && \
	size=$$(wc -c < "$$tmp" | tr -d ' '); \
	echo "Built ramen: $$size bytes (limit $(MAX_BINARY_BYTES))"; \
	if [ "$$size" -gt "$(MAX_BINARY_BYTES)" ]; then \
		echo "Binary size $$size exceeds limit $(MAX_BINARY_BYTES) bytes"; \
		exit 1; \
	fi

bench:
	go test -run '^$$' -bench . -benchmem ./internal/...

bench-history:
	go test ./internal/store -run '^$$' -bench History -benchmem

# Blood 0.0.22 rewrite targets. Run these one at a time: Blood owns each
# package's build store and does not tolerate concurrent commands per package.
blood-check:
	cd blood && BLOOD_TOOLCHAIN=$(BLOOD_TOOLCHAIN) "$(BLOOD)" check

blood-lint:
	cd blood && BLOOD_TOOLCHAIN=$(BLOOD_TOOLCHAIN) "$(BLOOD)" lint

blood-test:
	cd blood && BLOOD_TOOLCHAIN=$(BLOOD_TOOLCHAIN) "$(BLOOD)" test

blood-build:
	mkdir -p $(BLOOD_OUT)
	cd blood && BLOOD_TOOLCHAIN=$(BLOOD_TOOLCHAIN) "$(BLOOD)" build cmd.main -o ../$(BLOOD_BIN)
	rm -rf $(BLOOD_OUT)/web
	cp -R web $(BLOOD_OUT)/web

blood-bundle: blood-build
	rm -rf $(BLOOD_APP)
	mkdir -p $(BLOOD_APP)/Contents/MacOS $(BLOOD_APP)/Contents/Resources
	clang -fobjc-arc -O2 -Wall -Wextra -framework Cocoa -framework WebKit blood/macos/main.m -o $(BLOOD_APP)/Contents/MacOS/ramen
	cp $(BLOOD_BIN) $(BLOOD_APP)/Contents/MacOS/ramen-server
	cp blood/Info.plist $(BLOOD_APP)/Contents/Info.plist
	cp -R web $(BLOOD_APP)/Contents/Resources/web
	codesign --force --sign - $(BLOOD_APP)
	codesign --verify --deep --strict $(BLOOD_APP)

blood-clean:
	rm -rf $(BLOOD_OUT) $(BLOOD_APP)
