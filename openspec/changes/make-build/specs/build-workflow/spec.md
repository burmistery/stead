# Сборка и проверки через make

## ADDED Requirements

### Requirement: Команды make
Корневой `Makefile` MUST предоставлять цели `build`, `ipa`, `install`,
`deploy`, `test`, `test-fast`, `test-go`, `test-packages`, `config`, `guest`,
`clean` и `help`.

#### Scenario: Справка по командам
- **WHEN** владелец выполняет `make` или `make help`
- **THEN** выводится список целей и переменных сборки

#### Scenario: Сборка приложения
- **WHEN** владелец выполняет `make build`
- **THEN** при изменённых исходниках собирается `App/xtool/Stead.app` с каталогами `.lproj`, а при неизменных выводится «сборка свежая» без запуска xtool

### Requirement: Свежесть артефактов
`build` и `ipa` MUST определять свежесть по отпечатку исходников и
переиспользовать готовые `.app` и `dist/Stead.ipa`; `FORCE=1` MUST
пересобирать гостя и движок, `STEAD_REBUILD=1` — приложение и `.ipa`.

#### Scenario: Принудительная пересборка
- **WHEN** владелец выполняет `make build STEAD_REBUILD=1`
- **THEN** приложение собирается заново независимо от отметки свежести

### Requirement: Установка на iPhone
`make install` (и `make deploy`) MUST собирать свежий `dist/Stead.ipa` и
устанавливать его на iPhone; `TRANSPORT=auto|usb|wifi` MUST задавать способ
подключения, а `TRANSPORT=usb` MUST NOT использовать Wi‑Fi.

#### Scenario: Установка по Wi‑Fi
- **WHEN** iPhone не подключён по USB и виден в сети, а владелец выполняет `make install`
- **THEN** подписанный `.ipa` устанавливается через `pymobiledevice3 apps install`

#### Scenario: Установка только по USB
- **WHEN** владелец выполняет `make install TRANSPORT=usb` без подключённого по USB iPhone
- **THEN** команда завершается ошибкой и не пытается ставить по Wi‑Fi

### Requirement: Тесты
`make test` MUST запускать все Swift-тесты `SteadCore` (с `TEST_FILTER` — только
подходящие), `make test-fast` — быстрый фильтр `SteadCoreTests`, `make test-go`
— `go test ./...` гостевого агента.

#### Scenario: Полный прогон тестов
- **WHEN** владелец выполняет `make test`
- **THEN** вывод содержит `Executed N tests, with 0 failures`
