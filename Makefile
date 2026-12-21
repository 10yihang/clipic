APP := .build/Clipic.app
BIN := $(APP)/Contents/MacOS/Clipic
SOURCES := $(wildcard *.swift)

.PHONY: build run check bench
build: $(BIN)

ICON := $(APP)/Contents/Resources/AppIcon.icns

$(ICON): Tools/AppIcon.swift Makefile
	mkdir -p $(dir $@) .build/AppIcon.iconset
	xcrun swift Tools/AppIcon.swift .build/AppIcon.iconset
	iconutil -c icns .build/AppIcon.iconset -o $@

export CLIPIC_UPDATE_FEED_URL
RELEASE_APP := .build/release/Clipic.app
.PHONY: release-build
release-build:
	@case "$$CLIPIC_UPDATE_FEED_URL" in https://?*) ;; *) printf '请设置 HTTPS 更新地址 CLIPIC_UPDATE_FEED_URL\n' >&2; exit 1;; esac
	$(MAKE) -B APP="$(RELEASE_APP)" WITH_UPDATE_FEED=1 build

$(BIN): $(SOURCES) Info.plist Makefile $(ICON)
	mkdir -p $(dir $@)
	cp Info.plist $(APP)/Contents/Info.plist
ifeq ($(WITH_UPDATE_FEED),1)
	plutil -insert ClipicUpdateFeedURL -string "$$CLIPIC_UPDATE_FEED_URL" $(APP)/Contents/Info.plist
endif
	xcrun swiftc -target $$(uname -m)-apple-macos14 -O $(SOURCES) -o $@
	codesign --force --sign - $(APP) || { rm -f $@; exit 1; }
	touch $(APP)

check: build
	codesign --verify --strict $(APP)
	$(BIN) --check

bench: build
	$(BIN) --fixture | $(BIN) --bench $(BENCH_FLAGS)

run: build
	open $(APP)

.PHONY: storage-bench
storage-bench: .build/storage-bench
	@set -e; dir=$$(mktemp -d .build/storage.XXXXXX); \
	printf '本轮存储基准目录 %s\n' "$$dir"; \
	.build/storage-bench > "$$dir/storage.csv" 2> "$$dir/details.log" || { tee < "$$dir/details.log" >&2; exit 1; }; \
	touch "$$dir/PASS"; printf '存储基准已通过\n'

.build/storage-bench: Benchmarks/Storage.swift Makefile
	mkdir -p .build
	xcrun swiftc -warnings-as-errors -target $$(uname -m)-apple-macos14 -O $< -o $@

.PHONY: storage-stress
storage-stress: .build/storage-stress
	@.build/storage-stress

.build/storage-stress: Benchmarks/Stress.swift History.swift HistoryStore.swift Makefile
	mkdir -p .build
	xcrun swiftc -warnings-as-errors -target $$(uname -m)-apple-macos14 -O $(filter %.swift,$^) -o $@

.PHONY: storage-ui
storage-ui: build
	$(BIN) --fixture --tiff | $(BIN) --storage-ui $(BENCH_FLAGS)

.PHONY: large-images
large-images: build
	@$(BIN) --large-images $(BENCH_FLAGS)

.PHONY: tile-bench
tile-bench: .build/tile-bench
ifneq ($(strip $(BENCH_FLAGS)),)
ifneq ($(strip $(BENCH_FLAGS)),--quick)
	$(error tile-bench 仅支持空参数或 --quick)
endif
endif
	@set -e; dir=$$(mktemp -d .build/tiles.XXXXXX); \
	printf '视口实验目录 %s\n' "$$dir"; \
	.build/tile-bench $(BENCH_FLAGS) > "$$dir/views.csv" 2> "$$dir/build.csv" || { tee < "$$dir/build.csv" >&2; exit 1; }; \
	touch "$$dir/PASS"; printf '视口像素比对通过\n'

.build/tile-bench: Benchmarks/Tiles.swift Makefile
	mkdir -p .build
	xcrun swiftc -parse-as-library -warnings-as-errors -target $$(uname -m)-apple-macos14 -O $< -o $@

.PHONY: tile-windows
tile-windows: .build/tile-windows
	@set -e; dir=$$(mktemp -d .build/windows.XXXXXX); \
	printf 'Tile windows %s\n' "$$dir"; \
	for mode in fixture verify verify-surface capture capture-surface base tiles surface tiles surface base surface base tiles multi multi-surface; do \
		.build/tile-windows $$mode "$$dir" >> "$$dir/results.log" || { tee < "$$dir/results.log" >&2; exit 1; }; \
	done; touch "$$dir/PASS"; tee < "$$dir/results.log"

.build/tile-windows: $(SOURCES) Benchmarks/Tiles.swift Benchmarks/TileWindows.swift Makefile
	mkdir -p .build
	xcrun swiftc -warnings-as-errors -D TILE_WINDOWS -target $$(uname -m)-apple-macos14.4 -O $(filter %.swift,$^) -o $@

.PHONY: tile-recovery
tile-recovery: .build/tile-windows
	@set -e; dir=$$(mktemp -d .build/windows.XXXXXX); \
	printf 'Tile recovery %s\n' "$$dir"; \
	for mode in fixture verify-pages capture-pages surface direct pages direct pages surface pages surface direct multi-pages long-surface long-pages; do \
		.build/tile-windows $$mode "$$dir" >> "$$dir/results.log" || { tee < "$$dir/results.log" >&2; exit 1; }; \
	done; touch "$$dir/PASS"

.PHONY: panel-shots panel-speed
panel-shots: .build/panel-bench
	@dir=$$(mktemp -d .build/panel.XXXXXX); printf '%s\n' "$$dir"; .build/panel-bench shots "$$dir"

panel-speed: .build/panel-bench $(BIN)
	@$(BIN) --large-fixtures | .build/panel-bench speed

.build/panel-bench: $(SOURCES) Benchmarks/PanelBench.swift Makefile
	mkdir -p .build
	xcrun swiftc -warnings-as-errors -D PANEL_BENCH -target $$(uname -m)-apple-macos14.4 -O $(filter %.swift,$^) -o $@

.PHONY: panel-idle
panel-idle: .build/panel-bench
	.build/panel-bench idle
