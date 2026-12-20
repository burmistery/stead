# Решения: скрыть внутренние детали в UI

## Словарь

| Внутреннее | В интерфейсе |
|---|---|
| Docker, Docker Engine, движок | ядро (в подписях), «Ядро» (название окна) |
| Docker Hub, docker.io | Каталог образов; в подписях — «каталог» |
| Docker-образ | образ |
| контейнер | приложение |
| ВМ, виртуальная машина, QEMU, гость | ядро (где речь о движке); сами слова не показываются |
| Linux, Alpine Linux, containerd | не показываются |
| `docker run` | команда запуска |

## Где чистим

- SwiftUI: все экраны и компоненты `App/Sources/Stead/UI/*.swift`, `ContentView.swift`,
  `EngineController` — только пользовательские статусы, ошибки, `operationStage`,
  `containerLogsText`, `volumesError`, кнопка включения/выключения.
- Локализация `App/Localization/{ru,en}.lproj/InfoPlist.strings`; ключи
  `en.lproj/Localizable.strings` синхронизируются с новыми русскими строками.
- Бэкенд (dev): `Sources/SteadCore` (`EngineStatus`, `RegistryAccounts`),
  `DockerAPIKit` (`DockerErrorText`, `DockerClient`), `OCIKit` (`RegistryClient`,
  `RegistryAuth`), `App/Support/Info.template.plist` — пользовательские строки.

## Не трогаем

- Экран «О программе».
- Технический журнал: `log.*`-сообщения и сырой вывод консоли Linux/QEMU.
- Внутренние имена категорий логов и `UserDefaults`-ключи.
