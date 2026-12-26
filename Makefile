# Сборка, установка на iPhone и проверки Stead.
#
#   make build      debug .app в App/xtool/
#   make ipa        подписанный .ipa в dist/Stead.ipa
#   make install    собрать .ipa и установить на подключённый iPhone
#   make test       все Swift-тесты (SteadCore)
#   make test-fast  быстрые тесты SteadCore
#   make help       все цели и переменные
#
# Переменные: FORCE=1 — пересобрать гостя и движок, STEAD_REBUILD=1 —
# пересобрать .app/.ipa принудительно, ARGS="…" — дополнительные аргументы
# xtool dev build, TRANSPORT=auto|usb|wifi — способ установки, TEST_FILTER=…
# — фильтр swift test, PACKAGES="DockerAPIKit OCIKit" — пакеты для test-packages.

SHELL := /bin/bash
.SHELLFLAGS := -eu -o pipefail -c
.ONESHELL:
.DEFAULT_GOAL := help

ROOT := $(patsubst %/,%,$(dir $(abspath $(lastword $(MAKEFILE_LIST)))))
APP := $(ROOT)/App
IPA := $(ROOT)/dist/Stead.ipa
BUILD_STAMP := $(APP)/xtool/.stead-build.stamp
IPA_STAMP := $(ROOT)/dist/Stead.ipa.stamp
GO_BIN := $(HOME)/.cache/stead/go-toolchain/go/bin

FORCE ?= 0
STEAD_REBUILD ?= 0
TRANSPORT ?= auto
ARGS ?=
TEST_FILTER ?=
PACKAGES ?= all

export FORCE STEAD_REBUILD

export PATH := $(HOME)/.local/swift/usr/bin:$(PATH)

override ROOT := $(ROOT)
override APP := $(APP)
override IPA := $(IPA)
override BUILD_STAMP := $(BUILD_STAMP)
override IPA_STAMP := $(IPA_STAMP)
override GO_BIN := $(GO_BIN)

CACHE_DIR := $(shell printf '%s' "$${STEAD_CACHE:-$${XDG_CACHE_HOME:-$$HOME/.cache}/stead}")
ENGINE_CACHE := $(CACHE_DIR)/engine
GUEST_CACHE := $(CACHE_DIR)/guest

XTOOL := $(shell p="$$(command -v xtool 2>/dev/null || true)"; [ -n "$$p" ] || p="$$HOME/.local/bin/xtool"; [ ! -x "$$p.lib" ] || p="$$p.lib"; printf '%s' "$$p")

# Отпечаток исходников, из которых собирается .app/.ipa: код приложения и ядра,
# локальные пакеты, конфиг, локализация, иконка, гость и метаданные кэша движка.
# Документация и тесты в отпечаток не входят: их правка не требует пересборки.
FINGERPRINT = $(shell cd "$(ROOT)" && { \
	printf 'version:%s\n' "$$(tr -d '[:space:]' < "$(ROOT)/VERSION" 2>/dev/null || true)"; \
	sha256sum Package.swift App/Package.swift App/xtool.yml config/stead.json \
		scripts/gen_config.py scripts/gen-config.sh \
		scripts/appicon.svg scripts/appicon.png scripts/make-appicon.sh \
		scripts/gen-build-info.sh scripts/prepare-guest.sh scripts/fetch-engine.sh \
		guest/build.sh 2>/dev/null || true; \
	find App/Sources App/Support App/Localization Sources/SteadCore \
		guest/init guest/agent -type f \
		! -name Info.plist ! -name 'Info.plist.tmp.*' -print0 2>/dev/null | \
		LC_ALL=C sort -z | xargs -0 -r sha256sum; \
	for p in "$(ROOT)"/.packages/*; do \
		[ -d "$$p/Sources" ] || continue; \
		find "$$p/Sources" -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum; \
		for f in Package.swift Package.resolved; do \
			[ -f "$$p/$$f" ] && sha256sum "$$p/$$f"; \
		done; \
	done; \
	git -C "$(ROOT)" submodule status -- .packages 2>/dev/null || true; \
	[ -f "$(GUEST_CACHE)/guest.img.stamp" ] && cat "$(GUEST_CACHE)/guest.img.stamp"; \
	find "$(ENGINE_CACHE)/frameworks" "$(ENGINE_CACHE)/bios" -type f -printf '%P %s %T@\n' 2>/dev/null | \
		LC_ALL=C sort; \
} | sha256sum | cut -d' ' -f1)

.PHONY: help build ipa install deploy test test-fast test-go test-packages config guest clean

help:
	@printf '%s\n' \
		'Stead — сборка, установка на iPhone и проверки:' \
		'  make build               собрать debug .app в App/xtool/' \
		'  make ipa                 подписанный .ipa в dist/Stead.ipa' \
		'  make install             собрать .ipa и установить на подключённый iPhone' \
		'  make deploy              то же, что install' \
		'  make test                все Swift-тесты (SteadCore)' \
		'  make test-fast           быстрые тесты SteadCore' \
		'  make test-go             тесты гостевого агента (go test)' \
		'  make test-packages       swift test в локальных пакетах .packages' \
		'  make config              перегенерировать конфиги из config/stead.json' \
		'  make guest               собрать гостевой образ для бандла' \
		'  make clean               удалить артефакты сборки приложения (.build, App/xtool, dist)' \
		'' \
		'Переменные:' \
		'  FORCE=1                  пересобрать гостя и движок (не только приложение)' \
		'  STEAD_REBUILD=1          пересобрать .app/.ipa, даже если свежие' \
		'  ARGS="…"                 дополнительные аргументы xtool dev build' \
		'  TRANSPORT=auto|usb|wifi  способ установки для make install (по умолчанию auto)' \
		'  TEST_FILTER=…            фильтр swift test для make test' \
		'  PACKAGES="DockerAPIKit OCIKit" пакеты для make test-packages (по умолчанию all)'

config:
	"$(ROOT)/scripts/gen-config.sh"

guest:
	FORCE="$(FORCE)" "$(ROOT)/scripts/gen-config.sh"
	FORCE="$(FORCE)" "$(ROOT)/scripts/prepare-guest.sh"

test:
	"$(ROOT)/scripts/fetch-packages.sh"
	"$(ROOT)/scripts/gen-config.sh"
	cd "$(ROOT)"
	if [ -n "$(TEST_FILTER)" ]; then
		swift test --filter "$(TEST_FILTER)"
	else
		swift test
	fi

test-fast:
	"$(ROOT)/scripts/fetch-packages.sh"
	"$(ROOT)/scripts/gen-config.sh"
	cd "$(ROOT)"
	swift test --filter SteadCoreTests

test-go:
	export PATH="$(GO_BIN):$$PATH"
	cd "$(ROOT)/guest/agent"
	go test ./...

test-packages:
	for p in "$(ROOT)"/.packages/*; do
		[ -d "$$p/Tests" ] || continue
		name="$$(basename "$$p")"
		if [ "$(PACKAGES)" != "all" ]; then
			case " $(PACKAGES) " in
				*" $$name "*) ;;
				*) continue ;;
			esac
		fi
		printf '==> swift test: %s\n' "$$name"
		(cd "$$p" && swift test)
	done

build:
	@set -euo pipefail
	info() { printf '==> %s\n' "$$*"; }
	die() { printf 'ОШИБКА: %s\n' "$$*" >&2; exit 1; }
	APP="$(APP)"
	ROOT="$(ROOT)"
	XTOOL="$(XTOOL)"
	BUILD_STAMP="$(BUILD_STAMP)"
	FP="$(FINGERPRINT)"
	[ -x "$$XTOOL" ] || die "не найден xtool"
	app_of_build() { ls -d "$$APP"/xtool/*.app 2>/dev/null | head -1 || true; }
	copy_localizations() {
		local app="$$1"
		local loc="$${STEAD_LOCALIZATION_DIR:-$$APP/Localization}"
		[ -d "$$app" ] || die "не найден собранный .app: $$app"
		rm -rf "$$app/ru.lproj" "$$app/en.lproj"
		if [ ! -d "$$loc" ]; then
			info "App/Localization нет — ru.lproj/en.lproj не добавляю"
			return 0
		fi
		local copied=0 lang dir file
		for lang in ru en; do
			dir="$$loc/$$lang.lproj"
			[ -d "$$dir" ] || {
				info "нет $$dir — пропускаю"
				continue
			}
			for file in Localizable.strings InfoPlist.strings; do
				[ -f "$$dir/$$file" ] || die "в $$dir нет $$file"
			done
			rm -rf "$$app/$$lang.lproj"
			cp -R "$$dir" "$$app/$$lang.lproj"
			copied=$$((copied + 1))
		done
		if [ "$$copied" -eq 0 ]; then
			info "в App/Localization нет ru.lproj/en.lproj — пропускаю"
		else
			info "локализация: каталоги .lproj добавлены в $$(basename "$$app")"
		fi
	}
	prepare() {
		"$$ROOT/scripts/fetch-packages.sh"
		"$$ROOT/scripts/gen-config.sh"
		"$$ROOT/scripts/prepare-guest.sh"
		"$$ROOT/scripts/fetch-engine.sh" "$$APP"
		"$$ROOT/scripts/gen-build-info.sh"
		"$$ROOT/scripts/make-appicon.sh" >/dev/null
		bash "$$ROOT/scripts/check-engine.sh" "$$APP"
	}
	app="$$(app_of_build)"
	fresh=0
	if [ "$(FORCE)" != "1" ] && [ "$(STEAD_REBUILD)" != "1" ] && \
	   [ -f "$$BUILD_STAMP" ] && [ "$$(cat "$$BUILD_STAMP")" = "$$FP" ] && \
	   [ -n "$$app" ] && [ -d "$$app" ] && [ -x "$$app/Stead" ] && \
	   [ -s "$$app/guest.img.zlib" ] && [ -f "$$app/Info.plist" ]; then
		fresh=1
		[ ! -d "$$APP/Localization/ru.lproj" ] || [ -f "$$app/ru.lproj/Localizable.strings" ] || fresh=0
		[ ! -d "$$APP/Localization/en.lproj" ] || [ -f "$$app/en.lproj/Localizable.strings" ] || fresh=0
	fi
	if [ "$$fresh" = "1" ]; then
		info "сборка свежая — пересборка не нужна: $$app"
		exit 0
	fi
	rm -f "$$BUILD_STAMP"
	prepare
	info "xtool dev build (debug)"
	cd "$$APP"
	"$$ROOT/scripts/filter-noise.sh" "$$XTOOL" dev build -c debug $(ARGS)
	app="$$(app_of_build)"
	[ -n "$$app" ] || die "после сборки не найден .app в $$APP/xtool"
	copy_localizations "$$app"
	mkdir -p "$$(dirname "$$BUILD_STAMP")"
	printf '%s\n' "$$FP" > "$$BUILD_STAMP"
	info "готово: $$app"

ipa:
	@set -euo pipefail
	info() { printf '==> %s\n' "$$*"; }
	die() { printf 'ОШИБКА: %s\n' "$$*" >&2; exit 1; }
	APP="$(APP)"
	ROOT="$(ROOT)"
	XTOOL="$(XTOOL)"
	BUILD_STAMP="$(BUILD_STAMP)"
	IPA_STAMP="$(IPA_STAMP)"
	IPA="$(IPA)"
	FP="$(FINGERPRINT)"
	[ -x "$$XTOOL" ] || die "не найден xtool"
	copy_localizations() {
		local app="$$1"
		local loc="$${STEAD_LOCALIZATION_DIR:-$$APP/Localization}"
		[ -d "$$app" ] || die "не найден собранный .app: $$app"
		rm -rf "$$app/ru.lproj" "$$app/en.lproj"
		if [ ! -d "$$loc" ]; then
			info "App/Localization нет — ru.lproj/en.lproj не добавляю"
			return 0
		fi
		local copied=0 lang dir file
		for lang in ru en; do
			dir="$$loc/$$lang.lproj"
			[ -d "$$dir" ] || {
				info "нет $$dir — пропускаю"
				continue
			}
			for file in Localizable.strings InfoPlist.strings; do
				[ -f "$$dir/$$file" ] || die "в $$dir нет $$file"
			done
			rm -rf "$$app/$$lang.lproj"
			cp -R "$$dir" "$$app/$$lang.lproj"
			copied=$$((copied + 1))
		done
		if [ "$$copied" -eq 0 ]; then
			info "в App/Localization нет ru.lproj/en.lproj — пропускаю"
		else
			info "локализация: каталоги .lproj добавлены в $$(basename "$$app")"
		fi
	}
	prepare() {
		"$$ROOT/scripts/fetch-packages.sh"
		"$$ROOT/scripts/gen-config.sh"
		"$$ROOT/scripts/prepare-guest.sh"
		"$$ROOT/scripts/fetch-engine.sh" "$$APP"
		"$$ROOT/scripts/gen-build-info.sh"
		"$$ROOT/scripts/make-appicon.sh" >/dev/null
		bash "$$ROOT/scripts/check-engine.sh" "$$APP"
	}
	if [ "$(FORCE)" != "1" ] && [ "$(STEAD_REBUILD)" != "1" ] && \
	   [ -f "$$IPA_STAMP" ] && [ "$$(cat "$$IPA_STAMP")" = "$$FP" ] && [ -s "$$IPA" ]; then
		info "ipa свежий — пересборка не нужна: $$IPA"
		exit 0
	fi
	rm -f "$$IPA_STAMP"
	mkdir -p "$$ROOT/dist"
	info "подписанный .ipa (debug)"
	if "$$ROOT/scripts/sign-ipa.sh" --check >/dev/null 2>&1; then
		"$(MAKE)" --no-print-directory -C "$$ROOT" build
		"$$ROOT/scripts/sign-ipa.sh"
		printf '%s\n' "$$FP" > "$$IPA_STAMP"
		info "ipa: $$IPA"
		exit 0
	fi
	info "действующего профиля нет — подпись через xtool (нужен Apple ID)"
	rm -f "$$BUILD_STAMP"
	prepare
	cd "$$APP"
	"$$ROOT/scripts/filter-noise.sh" "$$XTOOL" dev build -c debug -s -i $(ARGS)
	ipa_file="$$(find "$$APP" "$$ROOT/dist" -maxdepth 3 -name '*.ipa' -newermt '-10 minutes' 2>/dev/null | head -1 || true)"
	if [ -n "$$ipa_file" ]; then
		mkdir -p "$$ROOT/dist"
		if [ "$$(dirname "$$ipa_file")" != "$$ROOT/dist" ]; then
			mv -f "$$ipa_file" "$$ROOT/dist/"
			ipa_file="$$ROOT/dist/$$(basename "$$ipa_file")"
		fi
		app="$$(ls -d "$$APP"/xtool/*.app 2>/dev/null | head -1 || true)"
		if [ -n "$$app" ]; then
			copy_localizations "$$app"
			"$$ROOT/scripts/sign-ipa.sh"
			ipa_file="$$IPA"
			info "ipa: $$ipa_file"
		else
			info "ПРЕДУПРЕЖДЕНИЕ: .app не найден после подписи xtool — .lproj в .ipa не попали"
			info "ipa: $$ipa_file"
		fi
		printf '%s\n' "$$FP" > "$$BUILD_STAMP"
		printf '%s\n' "$$FP" > "$$IPA_STAMP"
	else
		die "ipa собран, но файл не найден в App/ или dist/"
	fi

install:
	@set -euo pipefail
	info() { printf '==> %s\n' "$$*"; }
	die() { printf 'ОШИБКА: %s\n' "$$*" >&2; exit 1; }
	ROOT="$(ROOT)"
	IPA="$(IPA)"
	INSTALL_TIMEOUT=1200
	find_tool() {
		local name="$$1" fallback="$$2" found direct
		found="$$(command -v "$$name" 2>/dev/null || true)"
		[ -n "$$found" ] || found="$$fallback"
		[ -x "$$found" ] || {
			printf ''
			return 0
		}
		direct="$${found}.lib"
		if [ -x "$$direct" ]; then
			printf '%s' "$$direct"
		else
			printf '%s' "$$found"
		fi
	}
	XTOOL="$$(find_tool xtool "$$HOME/.local/bin/xtool")"
	PMD3="$$(find_tool pymobiledevice3 "$$HOME/.local/pymd3/bin/pymobiledevice3")"
	[ -x "$$XTOOL" ] || die "не найден xtool"
	TRANSPORT="$(TRANSPORT)"
	case "$$TRANSPORT" in
		auto|usb|wifi) ;;
		*) die "TRANSPORT должен быть auto, usb или wifi (сейчас: $$TRANSPORT)" ;;
	esac
	AUTH="$$(timeout 20 "$$XTOOL" auth status 2>&1 || true)"
	case "$$AUTH" in
		*"Logged in"*) ;;
		*) die "нет подписи: выполните «xtool auth login» и повторите make install" ;;
	esac
	SDK="$$(timeout 20 "$$XTOOL" sdk status 2>&1 | head -1 || true)"
	case "$$SDK" in
		*installed*) ;;
		*) die "не установлен iOS SDK: выполните «xtool sdk install <путь к Xcode.xip>»" ;;
	esac
	info "сборка .ipa"
	"$(MAKE)" --no-print-directory -C "$$ROOT" ipa
	BUILT_IPA="$$(ls -t "$$ROOT"/dist/*.ipa 2>/dev/null | head -1 || true)"
	[ -n "$$BUILT_IPA" ] && [ -f "$$BUILT_IPA" ] || die "сборка не дала .ipa в $$ROOT/dist"
	if [ "$$(readlink -f "$$BUILT_IPA")" != "$$(readlink -f "$$IPA")" ]; then
		cp -f "$$BUILT_IPA" "$$IPA"
	fi
	usb_connected() {
		local vendor
		for vendor in /sys/bus/usb/devices/*/idVendor; do
			[ -r "$$vendor" ] || continue
			[ "$$(cat "$$vendor" 2>/dev/null || true)" = "05ac" ] && return 0
		done
		return 1
	}
	wifi_visible() {
		[ -n "$$PMD3" ] || return 1
		timeout 20 "$$PMD3" bonjour mobdev2 2>/dev/null | grep -q '"UniqueDeviceID"'
	}
	if [ "$$TRANSPORT" = "usb" ]; then
		usb_connected || die "iPhone по USB не подключён (TRANSPORT=usb). Собранный .ipa: $$IPA"
	fi
	rc=1
	if [ "$$TRANSPORT" != "wifi" ] && usb_connected; then
		info "установка по USB"
		[ -n "$$PMD3" ] || die "не найден pymobiledevice3 ($$HOME/.local/pymd3/bin/pymobiledevice3) — им ставится уже подписанный .ipa; xtool install переподписывает его и ставит вторую копию с удвоенным bundle id"
		set +e
		timeout "$$INSTALL_TIMEOUT" "$$PMD3" apps install --streaming "$$IPA"
		rc=$$?
		set -e
		if [ "$$rc" != 0 ] && [ "$$TRANSPORT" = "auto" ]; then
			info "по USB не вышло (код $$rc) — пробую Wi-Fi"
		fi
	elif [ "$$TRANSPORT" = "auto" ]; then
		info "iPhone по USB не подключён — пробую Wi-Fi"
	fi
	if [ "$$rc" != 0 ] && [ "$$TRANSPORT" != "usb" ]; then
		if ! wifi_visible; then
			die "iPhone не найден ни по USB, ни по Wi-Fi: подключите кабелем или включите Wi-Fi-установку (телефон и компьютер в одной сети; один раз по кабелю: pymobiledevice3 lockdown wifi-connections on, затем переподключитесь по Wi-Fi). Собранный .ipa: $$IPA"
		fi
		info "установка по Wi-Fi"
		set +e
		timeout "$$INSTALL_TIMEOUT" "$$PMD3" apps install --streaming --mobdev2 "$$IPA"
		rc=$$?
		set -e
	fi
	if [ "$$rc" = 124 ]; then
		die "установка не завершилась за $$INSTALL_TIMEOUT с — разблокируйте iPhone и повторите. Собранный .ipa: $$IPA"
	fi
	if [ "$$rc" != 0 ]; then
		die "не удалось установить (код $$rc): проверьте, что iPhone разблокирован, доверен компьютеру и включён режим разработчика. Собранный .ipa: $$IPA"
	fi
	BANNER="$$("$$ROOT/scripts/gen-build-info.sh" --banner "$$ROOT/App/Resources/build-info.json" 2>/dev/null || true)"
	[ -n "$$BANNER" ] && printf '==> %s\n' "$$BANNER"
	printf '==> Stead установлен — откройте его на телефоне\n'

deploy: install

clean:
	rm -rf "$(ROOT)/.build" "$(ROOT)/App/.build" "$(ROOT)/App/xtool" "$(ROOT)/dist"
	rm -f "$(ROOT)/App/Support/Info.plist"
	printf '==> артефакты сборки приложения удалены\n'
