# Задачи

- [x] 1.1 Корневой `Makefile`: цели `build`, `ipa`, `install`/`deploy`, `test`, `test-fast`, `test-go`, `test-packages`, `config`, `guest`, `clean`, `help`; отпечаток и свежесть сборки, локализация, подпись, установка USB/Wi‑Fi перенесены из скриптов
- [x] 1.2 Удалены `scripts/ios.sh`, `scripts/install.sh`, `scripts/test.sh`; ссылки в комментариях скриптов и `Package.swift` обновлены
- [x] 1.3 Проверено: `make test` (180 тестов), `make test-fast`, `make test-go`, `make test-packages`, `make build` (822), `make ipa`, `make install` по Wi‑Fi (Stead 0.5 (822)); `openspec validate make-build --strict`
