# Настройки ядра без запущенного ядра

## ADDED Requirements

### Requirement: Первичная настройка не выглядит обычным запуском
`EngineStatus` MUST помечать холодный первый запуск как `isFirstRunSetup` и
заголовками «Первичная настройка»/«Готовлю быстрый запуск»; после снятия
снимка ядро MUST оставаться выключенным до нажатия «Включить ядро».

#### Scenario: Первый холодный запуск
- **WHEN** ядро запускается без системного снимка
- **THEN** `status.isFirstRunSetup == true`, а заголовок не содержит «Запускаю ядро»

#### Scenario: Снимок готов
- **WHEN** первичная настройка завершена
- **THEN** `status.phase == .idle` и деталь просит нажать «Включить ядро»

### Requirement: Журналы и место на диске доступны без ядра
`EngineController.logStorage()`, `updateLogRetention(...)` и `pruneLogsNow()`
MUST работать при выключенном ядре через `data.img`; занятое и свободное место
`data.img`/`images.img` MUST читаться из ext4 (`dataDiskSpace`, `imagesDiskSpace`).

#### Scenario: Журналы при выключенном ядре
- **WHEN** ядро выключено и UI запрашивает `logStorage()` или `pruneLogsNow()`
- **THEN** данные читаются/очищаются через `LocalLogStore` без запуска гостя

#### Scenario: Диск данных без ядра
- **WHEN** UI вызывает `refreshDataDiskSize()` при выключенном ядре
- **THEN** `dataDiskSpace` содержит capacityBytes, usedBytes и freeBytes файловой системы `data.img`

### Requirement: Системная сводка без ядра
`loadSystemInfo()` MUST при выключенном ядре заполнять `systemInfo` локальными
данными (процессоры, память, приложения, образы), а не оставлять экран пустым.

#### Scenario: Экран «Система» выключенного ядра
- **WHEN** ядро выключено и экран запрашивает `loadSystemInfo()`
- **THEN** `systemInfo` содержит число vCPU, память плана и счётчики локальных приложений и образов
