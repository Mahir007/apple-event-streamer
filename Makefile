BINARY  := apple-event-streamer
VERSION ?= 0.0.0-dev

# Go has no optimisation level or LTO to turn up. In release, those flags are
# for the C that cgo compiles for Android.
PROFILE ?= fast
FAST_GCFLAGS := all=-N -l
FAST_CFLAGS  := -O0 -g
ifeq ($(PROFILE),fast)
PROFILE_GCFLAGS := $(FAST_GCFLAGS)
PROFILE_CFLAGS  := $(FAST_CFLAGS)
PROFILE_LDFLAGS :=
else ifeq ($(PROFILE),release)
PROFILE_GCFLAGS :=
PROFILE_CFLAGS  := -O3 -flto -ffunction-sections -fdata-sections
PROFILE_LDFLAGS := -s -w "-extldflags=-flto -Wl,--gc-sections"
else
$(error PROFILE is fast or release, not $(PROFILE))
endif

# The oldest CPUs the binaries run on.
export GOAMD64 := v2
export GOARM64 := v8.0

GOBUILD := go build -trimpath -tags nethttpomithttp2 -gcflags '$(PROFILE_GCFLAGS)' \
	-ldflags '$(PROFILE_LDFLAGS) -X main.version=$(VERSION)'
BUILD   := CGO_ENABLED=0 $(GOBUILD)
GOTEST  := go test -gcflags '$(FAST_GCFLAGS)'
TARGETS := linux/amd64 linux/arm64 android/amd64 android/arm64 windows/amd64 windows/arm64 darwin/universal

# Android binaries use cgo and the NDK in .ndk-version: Go's own DNS resolver
# doesn't work on Android, and android/amd64 can't link without cgo. API 23
# (Android 6) is the oldest version the mpv app runs on.
ANDROID_NDK ?= $(ANDROID_HOME)/ndk/$(shell cat .ndk-version)
ANDROID_API := 23
ANDROID_BIN := $(ANDROID_NDK)/toolchains/llvm/prebuilt/$(shell uname -s | tr A-Z a-z)-x86_64/bin

# CI's CPUs are newer than the minimum, so running a binary there doesn't show
# what it was built for.
# $(call checkcpu,OUTPUT)
checkcpu = go version -m $(1) | grep -qE 'GOAMD64=v2$$|GOARM64=v8\.0$$' || \
	{ echo "$(1) isn't built for x86-64-v2 or ARMv8.0"; exit 1; }

# $(call androidbuild,GOARCH,OUTPUT)
androidbuild = case $(1) in amd64) cpu=x86_64 march=x86-64-v2 ;; arm64) cpu=aarch64 march=armv8-a ;; esac; \
	GOOS=android GOARCH=$(1) CGO_ENABLED=1 CC="$(ANDROID_BIN)/$$cpu-linux-android$(ANDROID_API)-clang" \
	CGO_CFLAGS="$(PROFILE_CFLAGS) -march=$$march" $(GOBUILD) -o $(2) . && go run ./tools/androidelf $(2)

# Task Manager shows the version resource's description as the process name.
# The .syso exists only while that one build runs, so a stale version is never
# linked.
WINRES := go run ./tools/winres -name $(BINARY) -version '$(VERSION)' \
	-description 'Apple Event Streamer' -company Mahir007 -copyright 'Copyright © 2026 Mahir007'

# $(call gobuild,GOOS,GOARCH,OUTPUT)
gobuild = if [ $(1) = windows ]; then $(WINRES) -arch $(2) -o rsrc_windows_$(2).syso || exit 1; fi; \
	GOOS=$(1) GOARCH=$(2) $(BUILD) -o $(3) .; st=$$?; rm -f rsrc_windows_$(2).syso; [ $$st = 0 ]

# Installed into .bin, so that GOOS and GOARCH below choose what is analysed
# rather than how the tools are built.
STATICCHECK := honnef.co/go/tools/cmd/staticcheck@v0.8.2
GOVULNCHECK := golang.org/x/vuln/cmd/govulncheck@v1.9.0

.PHONY: build dist package test race vet lint clean

build:
	@$(call gobuild,$$(go env GOOS),$$(go env GOARCH),$(BINARY)$$(go env GOEXE))

dist:
	@test -d "$(ANDROID_NDK)" || { echo "Android builds need NDK $$(cat .ndk-version): set ANDROID_NDK to its folder"; exit 1; }
	@rm -rf dist && mkdir -p dist/.thin
	@for t in $(TARGETS); do \
		os=$${t%/*}; arch=$${t#*/}; ext=; [ $$os = windows ] && ext=.exe; \
		out=dist/$(BINARY)-$$os-$$arch$$ext; \
		echo "  $$out"; \
		if [ $$arch = universal ]; then \
			GOOS=darwin GOARCH=amd64 $(BUILD) -o dist/.thin/darwin-amd64 . && \
			GOOS=darwin GOARCH=arm64 $(BUILD) -o dist/.thin/darwin-arm64 . || exit 1; \
			for thin in dist/.thin/*; do $(call checkcpu,$$thin); done; \
			go run ./tools/macuniversal -o $$out dist/.thin/darwin-amd64 dist/.thin/darwin-arm64 || exit 1; \
		elif [ $$os = android ]; then \
			$(call androidbuild,$$arch,$$out) || exit 1; \
		else \
			$(call gobuild,$$os,$$arch,$$out) || exit 1; \
		fi; \
		[ $$arch = universal ] || $(call checkcpu,$$out); \
	done
	@rm -rf dist/.thin

# Archives are compressed in parallel, because zopfli (advzip) is slow and
# single-threaded. For reproducible archives, zip runs in UTC, because it stores
# local time, and xz single-threaded: each archive fits in one xz block, so
# threads don't speed it up, and with -T0 xz can fall back to its
# single-threaded mode, which writes a different file.
SOURCE_DATE_EPOCH ?= $(shell git log -1 --format=%ct 2>/dev/null || date +%s)
TAR := tar --format=gnu --owner=0 --group=0 --numeric-owner --sort=name

package: dist
	@stage=$$(mktemp -d) && trap 'rm -rf "$$stage"' EXIT && \
	go run ./tools/thirdparty -o "$$stage/THIRD_PARTY_LICENSES" && \
	pids= && for f in dist/$(BINARY)-*; do \
		( set -e; \
		t=$${f#dist/$(BINARY)-}; t=$${t%.exe}; os=$${t%-*}; \
		name=$(BINARY)_$(VERSION)_$$t; ext=; [ $$os = windows ] && ext=.exe; \
		mkdir -m 755 "$$stage/$$name"; \
		install -m 755 $$f "$$stage/$$name/$(BINARY)$$ext"; \
		install -m 644 LICENSE "$$stage/THIRD_PARTY_LICENSES" "$$stage/$$name/"; \
		touch -d @$(SOURCE_DATE_EPOCH) "$$stage/$$name" "$$stage/$$name"/*; \
		if [ $$os = windows ]; then \
			(cd "$$stage" && find $$name | LC_ALL=C sort | TZ=UTC zip -9 -X -q -@ $$name.zip && \
				advzip -z -4 -q $$name.zip); \
			mv "$$stage/$$name.zip" dist/; \
		else \
			$(TAR) -C "$$stage" -cf - $$name | xz -9e -T1 > dist/$$name.tar.xz; \
		fi; \
		rm $$f; echo "  dist/$$name" ) & pids="$$pids $$!"; \
	done; \
	fail=0; for p in $$pids; do wait $$p || fail=1; done; [ $$fail = 0 ] && \
	cd dist && for a in *.tar.xz *.zip; do sha256sum $$a > $$a.sha256; done

test:
	$(GOTEST) ./...

race:
	CGO_ENABLED=1 CGO_CFLAGS='$(FAST_CFLAGS)' $(GOTEST) -race ./...

# termux-docker has Android's libc and linker. The tools only run on the computer
# doing the build, so their tests aren't included.
test-android:
	@test -d "$(ANDROID_NDK)" || { echo "Android tests need NDK $$(cat .ndk-version): set ANDROID_NDK to its folder"; exit 1; }
	@mkdir -p .bin/android-test
	@GOOS=android GOARCH=amd64 CGO_ENABLED=1 CC="$(ANDROID_BIN)/x86_64-linux-android$(ANDROID_API)-clang" \
		CGO_CFLAGS='$(FAST_CFLAGS)' $(GOTEST) -c -o .bin/android-test/ . ./internal/...
	@docker run --rm -v "$(CURDIR):/mnt/repo:ro" "$(TERMUX_IMAGE)" sh -c ' \
		fail=0; \
		cd /mnt/repo; \
		for d in . internal/*; do \
			n=$${d##*/}; [ $$d = . ] && n=$(BINARY); \
			if (cd $$d && /mnt/repo/.bin/android-test/$$n.test) >"$$TMPDIR/out" 2>&1; then echo "ok    $$d"; \
			else cat "$$TMPDIR/out"; echo "FAIL  $$d"; fail=1; fi; \
		done; \
		exit $$fail'

# Android is checked as arm64 only: android/amd64 won't even type-check without
# cgo, and the two compile the same files.
vet:
	@for t in linux/amd64 linux/arm64 android/arm64 windows/amd64 windows/arm64 darwin/amd64 darwin/arm64; do \
		GOOS=$${t%/*} GOARCH=$${t#*/} go vet ./... || exit 1; \
	done

# Run for each OS, because both tools see only that OS's files.
lint:
	@GOBIN=$(CURDIR)/.bin go install $(STATICCHECK) && \
	GOBIN=$(CURDIR)/.bin go install $(GOVULNCHECK) && \
	for t in linux/amd64 android/arm64 windows/amd64 darwin/amd64; do \
		echo "  $${t%/*}"; \
		GOOS=$${t%/*} GOARCH=$${t#*/} .bin/staticcheck ./... || exit 1; \
		GOOS=$${t%/*} GOARCH=$${t#*/} .bin/govulncheck ./... || exit 1; \
	done

clean:
	rm -rf dist .bin $(BINARY) $(BINARY).exe rsrc_windows_*.syso
