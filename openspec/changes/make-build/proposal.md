# Proposal: Сборка через make

## Why

Сборка, установка на iPhone и тесты были разнесены по `scripts/ios.sh`,
`scripts/install.sh` и `scripts/test.sh`. Нужна одна точка входа `make` с
понятными целями под сборку, заливку на телефон, тестирование и остальные
действия.

## What Changes

- Корневой `Makefile` с целями: `build`, `ipa`, `install` (`deploy`), `test`,
  `test-fast`, `test-go`, `test-packages`, `config`, `guest`, `clean`, `help`.
- `scripts/ios.sh`, `scripts/install.sh`, `scripts/test.sh` удалены; их логика
  (отпечаток сборки, свежесть, локализация, подпись, USB/Wi‑Fi установка)
  перенесена в `Makefile`. Вспомогательные скрипты (`fetch-packages.sh`,
  `gen-config.sh`, `prepare-guest.sh`, `sign-ipa.sh` и др.) остаются.
- Переменные: `FORCE=1`, `STEAD_REBUILD=1`, `ARGS="…"`, `TRANSPORT=auto|usb|wifi`,
  `TEST_FILTER=…`, `PACKAGES="…"`.
