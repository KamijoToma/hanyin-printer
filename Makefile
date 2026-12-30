SWIFT ?= swift

# Full Xcode is needed for XCTest (`swift test`); release builds work with Command Line Tools alone.
ifeq ($(DEVELOPER_DIR),)
ifneq ($(wildcard /Applications/Xcode.app/Contents/Developer),)
export DEVELOPER_DIR := /Applications/Xcode.app/Contents/Developer
endif
endif

.PHONY: all build release debug test clean serve calibrate letter

all: release

# Release build, atomically installed to ./hanyin in the repo root.
build release:
	$(SWIFT) build -c release
	@cp .build/release/hanyin .hanyin.tmp
	@mv -f .hanyin.tmp ./hanyin
	@echo "Built: ./hanyin"

debug:
	$(SWIFT) build
	@cp .build/debug/hanyin .hanyin.tmp
	@mv -f .hanyin.tmp ./hanyin

test:
	$(SWIFT) test

clean:
	$(SWIFT) package clean
	rm -f ./hanyin .hanyin.tmp

serve: release
	./hanyin serve

calibrate: release
	./hanyin calibrate

# Letter-box API (printer + JSON API on 127.0.0.1:8080); expose with `tailscale funnel --bg 8080`.
letter: release
	./hanyin letter
