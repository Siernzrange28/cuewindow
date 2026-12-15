# CueWindow Makefile — builds the portable Rust core and macOS AppKit bundle.

CARGO ?= cargo
SWIFTC ?= swiftc
UNAME_S := $(shell uname -s)

BUILD_DIR := build
APP_NAME := CueWindow
APP_BUNDLE := $(BUILD_DIR)/$(APP_NAME).app
APP_CONTENTS := $(APP_BUNDLE)/Contents
APP_MACOS := $(APP_CONTENTS)/MacOS
APP_BIN := $(APP_MACOS)/$(APP_NAME)
RUST_LIB := target/release/libcuewindow_core.a
C_HEADER := mac/include/cuewindow_core.h
INFO_PLIST := mac/Info.plist
SWIFT_SOURCES := $(sort $(wildcard mac/Sources/*.swift))

.PHONY: all app rust-lib test rust-test self-test fmt clippy clean

all: app

rust-lib:
	$(CARGO) build --release --locked --offline

app: rust-lib
ifneq ($(UNAME_S),Darwin)
	@echo "error: make app requires macOS (Darwin) with swiftc and AppKit SDK." >&2
	@exit 1
endif
	@mkdir -p "$(APP_MACOS)"
	cp "$(INFO_PLIST)" "$(APP_CONTENTS)/Info.plist"
	$(SWIFTC) \
		-O \
		-import-objc-header "$(C_HEADER)" \
		$(SWIFT_SOURCES) \
		"$(RUST_LIB)" \
		-framework AppKit \
		-framework ApplicationServices \
		-framework AVFoundation \
		-framework CoreGraphics \
		-framework Speech \
		-o "$(APP_BIN)"
	@if command -v codesign >/dev/null 2>&1; then \
		codesign --force --sign - "$(APP_BUNDLE)" >/dev/null 2>&1 || true; \
	fi
	@echo "Built $(APP_BUNDLE)"

fmt:
	$(CARGO) fmt --check

clippy:
	$(CARGO) clippy --locked --offline --all-targets -- -D warnings

rust-test: fmt clippy
	$(CARGO) test --locked --offline

self-test: app
	"$(APP_BIN)" --self-test

test: rust-test
ifeq ($(UNAME_S),Darwin)
	$(MAKE) self-test
endif

clean:
	rm -rf "$(BUILD_DIR)" target
