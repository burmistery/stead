#!/usr/bin/env bash
# Сборка iOS-приложения Stead на Linux через xtool.
#
#   ./scripts/ios.sh build    debug .app в App/xtool/
#   ./scripts/ios.sh ipa      подписанный .ipa в dist/
#
# Установка на телефон — ./scripts/install.sh.
# Скрипт устройство не трогает: ни установки, ни запуска.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/App"
XTOOL="$(command -v xtool 2>/dev/null || true)"
[ -n "$XTOOL" ] || XTOOL="$HOME/.local/bin/xtool"
if [ -x "${XTOOL}.lib" ]; then
    XTOOL="${XTOOL}.lib"
fi

if [ -d "$HOME/.local/swift/usr/bin" ]; then
    export PATH="$HOME/.local/swift/usr/bin:$PATH"
fi

die() { printf 'ОШИБКА: %s\n' "$*" >&2; exit 1; }
info() { printf '==> %s\n' "$*"; }

# Отметки свежести: если исходники приложения и гостя не менялись с прошлой
# удачной сборки, xtool dev build и подпись не повторяются. Пересобрать
# приложение принудительно: STEAD_REBUILD=1 ./scripts/ios.sh build|ipa;
# FORCE=1 дополнительно пересобирает гостя и движок.
BUILD_STAMP="$APP/xtool/.stead-build.stamp"
IPA_STAMP="$ROOT/dist/Stead.ipa.stamp"

# Отпечаток исходников, из которых собирается .app/.ipa: код приложения и ядра,
# локальные пакеты, конфиг, локализация, иконка, гость и метаданные кэша движка.
# Документация и тесты в отпечаток не входят: их правка не требует пересборки.
build_fingerprint() {
    local cache guest_cache p
    cache="${STEAD_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/stead}/engine"
    guest_cache="${STEAD_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/stead}/guest"
    {
        printf 'version:%s\n' "$(tr -d '[:space:]' < "$ROOT/VERSION" 2>/dev/null || true)"
        (cd "$ROOT" && sha256sum \
            Package.swift App/Package.swift App/xtool.yml config/stead.json \
            scripts/gen_config.py scripts/gen-config.sh \
            scripts/appicon.svg scripts/make-appicon.sh \
            scripts/gen-build-info.sh scripts/prepare-guest.sh scripts/fetch-engine.sh \
            guest/build.sh 2>/dev/null || true)
        (cd "$ROOT" && find App/Sources App/Support App/Localization Sources/SteadCore \
            guest/init guest/agent -type f \
            ! -name Info.plist ! -name 'Info.plist.tmp.*' -print0 2>/dev/null |
            LC_ALL=C sort -z | xargs -0 -r sha256sum)
        for p in "$ROOT"/.packages/*; do
            [ -d "$p/Sources" ] || continue
            (cd "$ROOT" && find "$p/Sources" -type f -print0 |
                LC_ALL=C sort -z | xargs -0 -r sha256sum)
            (cd "$ROOT" && for f in Package.swift Package.resolved; do
                [ -f "$p/$f" ] && sha256sum "$p/$f"
            done)
        done
        git -C "$ROOT" submodule status -- .packages 2>/dev/null || true
        [ -f "$guest_cache/guest.img.stamp" ] && cat "$guest_cache/guest.img.stamp"
        find "$cache/frameworks" "$cache/bios" -type f -printf '%P %s %T@\n' 2>/dev/null |
            LC_ALL=C sort
    } | sha256sum | cut -d' ' -f1
}

app_of_build() {
    ls -d "$APP"/xtool/*.app 2>/dev/null | head -1 || true
}

# Свежий .app: отпечаток совпал, бандл на месте и в нём есть обязательные файлы.
build_fresh() {
    local fp="$1" app="$2"
    [ "${FORCE:-0}" != "1" ] && [ "${STEAD_REBUILD:-0}" != "1" ] || return 1
    [ -f "$BUILD_STAMP" ] && [ "$(cat "$BUILD_STAMP")" = "$fp" ] || return 1
    [ -n "$app" ] && [ -d "$app" ] || return 1
    [ -x "$app/Stead" ] && [ -s "$app/guest.img.zlib" ] && [ -f "$app/Info.plist" ] || return 1
    [ ! -d "$APP/Localization/ru.lproj" ] || [ -f "$app/ru.lproj/Localizable.strings" ] || return 1
    [ ! -d "$APP/Localization/en.lproj" ] || [ -f "$app/en.lproj/Localizable.strings" ] || return 1
    return 0
}

ipa_fresh() {
    local fp="$1"
    [ "${FORCE:-0}" != "1" ] && [ "${STEAD_REBUILD:-0}" != "1" ] || return 1
    [ -f "$IPA_STAMP" ] && [ "$(cat "$IPA_STAMP")" = "$fp" ] || return 1
    [ -s "$ROOT/dist/Stead.ipa" ]
}

write_stamp() {
    local file="$1" fp="$2"
    mkdir -p "$(dirname "$file")"
    printf '%s\n' "$fp" > "$file"
}

# Собирает .app, только если он не свежий; после успешной сборки пишет отметку.
ensure_app_build() {
    local fp="$1" app
    shift
    app="$(app_of_build)"
    if build_fresh "$fp" "$app"; then
        info "сборка свежая — пересборка не нужна: $app"
        return 0
    fi
    rm -f "$BUILD_STAMP"
    prepare
    info "xtool dev build (debug)"
    cd "$APP"
    "$ROOT/scripts/filter-noise.sh" "$XTOOL" dev build -c debug "$@"
    app="$(app_of_build)"
    [ -n "$app" ] || die "после сборки не найден .app в $APP/xtool"
    copy_localizations "$app"
    write_stamp "$BUILD_STAMP" "$fp"
    info "готово: $app"
}

# Каталоги локализации ru.lproj/en.lproj: xtool.yml resources копирует файлы
# плоско в корень .app, поэтому .lproj раскладываются после xtool dev build и
# до подписи/упаковки в .ipa. Каталог App/Localization готовит frontend;
# если его ещё нет, сборка не падает — просто без локализации.
copy_localizations() {
    local app="$1"
    local loc="${STEAD_LOCALIZATION_DIR:-$APP/Localization}"
    [ -d "$app" ] || die "не найден собранный .app: $app"
    # Убираем прежние каталоги, чтобы в бандле не осталась старая локализация.
    rm -rf "$app/ru.lproj" "$app/en.lproj"
    if [ ! -d "$loc" ]; then
        info "App/Localization нет — ru.lproj/en.lproj не добавляю"
        return 0
    fi
    local copied=0 lang dir file
    for lang in ru en; do
        dir="$loc/$lang.lproj"
        [ -d "$dir" ] || {
            info "нет $dir — пропускаю"
            continue
        }
        for file in Localizable.strings InfoPlist.strings; do
            [ -f "$dir/$file" ] || die "в $dir нет $file"
        done
        rm -rf "$app/$lang.lproj"
        cp -R "$dir" "$app/$lang.lproj"
        copied=$((copied + 1))
    done
    if [ "$copied" -eq 0 ]; then
        info "в App/Localization нет ru.lproj/en.lproj — пропускаю"
    else
        info "локализация: каталоги .lproj добавлены в $(basename "$app")"
    fi
}

prepare() {
    [ -x "$XTOOL" ] || die "не найден xtool"
    "$ROOT/scripts/fetch-packages.sh"
    "$ROOT/scripts/gen-config.sh"
    "$ROOT/scripts/prepare-guest.sh"
    "$ROOT/scripts/fetch-engine.sh" "$APP"
    "$ROOT/scripts/gen-build-info.sh"
    # Иконки перегенерируются перед каждой сборкой: App/Resources в .gitignore,
    # иначе в рабочей копии остаются старые PNG от прошлых версий.
    "$ROOT/scripts/make-appicon.sh" >/dev/null
    bash "$ROOT/scripts/check-engine.sh" "$APP"
}

cmd_build() {
    local fp
    fp="$(build_fingerprint)"
    ensure_app_build "$fp" "$@"
}

cmd_ipa() {
    local fp app ipa
    fp="$(build_fingerprint)"
    if ipa_fresh "$fp"; then
        info "ipa свежий — пересборка не нужна: $ROOT/dist/Stead.ipa"
        return 0
    fi
    rm -f "$IPA_STAMP"
    mkdir -p "$ROOT/dist"
    info "подписанный .ipa (debug)"
    # Если на диске есть действующий профиль (прошлый .ipa или готовый .app),
    # подписываем локально через rcodesign: это не зависит от внешнего
    # anisette-сервиса xtool. Полная подпись через xtool нужна, когда профиля
    # нет или он истёк, — тогда xtool запрашивает новый профиль у Apple.
    if "$ROOT/scripts/sign-ipa.sh" --check >/dev/null 2>&1; then
        ensure_app_build "$fp" "$@"
        "$ROOT/scripts/sign-ipa.sh"
        write_stamp "$IPA_STAMP" "$fp"
        info "ipa: $ROOT/dist/Stead.ipa"
        return 0
    fi
    info "действующего профиля нет — подпись через xtool (нужен Apple ID)"
    rm -f "$BUILD_STAMP"
    prepare
    cd "$APP"
    "$ROOT/scripts/filter-noise.sh" "$XTOOL" dev build -c debug -s -i "$@"
    ipa="$(find "$APP" "$ROOT/dist" -maxdepth 3 -name '*.ipa' -newermt '-10 minutes' 2>/dev/null | head -1)"
    if [ -n "$ipa" ]; then
        mkdir -p "$ROOT/dist"
        if [ "$(dirname "$ipa")" != "$ROOT/dist" ]; then
            mv -f "$ipa" "$ROOT/dist/"
            ipa="$ROOT/dist/$(basename "$ipa")"
        fi
        # xtool подписал .app и упаковал .ipa до копирования .lproj: кладём
        # каталоги в .app и переподписываем с профилем из только что созданного
        # .ipa (sign-ipa.sh возьмёт embedded.mobileprovision оттуда).
        app="$(app_of_build)"
        if [ -n "$app" ]; then
            copy_localizations "$app"
            "$ROOT/scripts/sign-ipa.sh"
            ipa="$ROOT/dist/Stead.ipa"
            info "ipa: $ipa"
        else
            info "ПРЕДУПРЕЖДЕНИЕ: .app не найден после подписи xtool — .lproj в .ipa не попали"
            info "ipa: $ipa"
        fi
        write_stamp "$BUILD_STAMP" "$fp"
        write_stamp "$IPA_STAMP" "$fp"
    else
        die "ipa собран, но файл не найден в App/ или dist/"
    fi
}

usage() {
    sed -n '2,/^set -euo/p' "$0" | sed -e 's/^# \{0,1\}//' -e '/^set -euo/d'
}

main() {
    local cmd="${1:-}"
    [ $# -gt 0 ] && shift || true
    case "$cmd" in
        build) cmd_build "$@" ;;
        ipa)   cmd_ipa "$@" ;;
        ''|-h|--help|help) usage ;;
        *) die "неизвестная команда: $cmd (доступны: build, ipa)" ;;
    esac
}

main "$@"
