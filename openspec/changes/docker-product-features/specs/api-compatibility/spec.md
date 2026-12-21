# api-compatibility

## ADDED Requirements

### Requirement: Интерактивный терминал и exec
Агент MUST реализовать `/containers/<id>/exec`, `/exec/<id>/start`
(включая hijack-поток и `Detach`), `/exec/<id>/resize`, `/exec/<id>/json`
и `/containers/<id>/attach`. `Tty`/`OpenStdin`/`Attach*` MUST учитываться
при создании и запуске контейнера.

#### Scenario: Выполнение команды
- **WHEN** клиент создаёт exec с `Cmd: ["echo","ok"]` и запускает его
- **THEN** поток содержит `ok`, а `GET /exec/<id>/json` отдаёт `Running:false`
  и `ExitCode:0`.

#### Scenario: Ресайз TTY
- **WHEN** клиент вызывает resize для активного exec
- **THEN** размер терминала задачи меняется без ошибки.

### Requirement: Живой TTY, оболочка и поток вывода
Контейнер с `Tty` MUST оставаться запущенным и принимать ввод через
`/containers/<id>/attach/input` в том числе после перезапуска; терминал по
умолчанию MUST открывать bash, если он есть в образе, иначе sh; поток exec
MUST не терять байты и отдавать вывод коалесцированными порциями; exec
остановленного контейнера MUST отвечать 409 с понятным текстом.

#### Scenario: TTY-контейнер живёт и после перезапуска
- **WHEN** создан контейнер с `Tty: true` и образом ubuntu, выполнены
  start, stop и снова start, затем отправлен ввод в `attach/input`
- **THEN** контейнер в состоянии `running`, а ввод доходит до оболочки.

#### Scenario: Выбор оболочки терминала
- **WHEN** терминал открывает exec с `Tty: true` и `Cmd: ["/bin/sh"]`
- **THEN** в образе с bash процессом становится bash, а без bash — sh.

#### Scenario: Коалесценция и порядок вывода exec
- **WHEN** процесс пишет мелкие порции и крупный вывод
- **THEN** байты приходят в исходном порядке, без потерь, а мелкие порции
  собираются до 8 КБ или 12 мс перед отдачей и Flush.

#### Scenario: Терминал остановленного контейнера
- **WHEN** клиент создаёт exec для остановленного контейнера
- **THEN** агент отвечает 409 с текстом «приложение … остановлено —
  запустите его, чтобы открыть терминал» и не создаёт exec-сессию.

### Requirement: Операции с образами и системой
Агент MUST отдавать `/images/<name>/json`, `POST /images/<name>/tag`,
`GET /images/save` (OCI-архив), `POST /images/prune`, `POST /images/load`,
`GET /info`, `GET /system/df`, `POST /containers/<id>/pause|unpause|wait`,
`GET /containers/<id>/top` и `POST /containers/<id>/commit`.

#### Scenario: Тег и инспекция образа
- **WHEN** клиент ставит тег `local/app:v1` на существующий образ
- **THEN** `GET /images/local/app:v1/json` отдаёт размер, digest, слои и
  конфигурацию образа.

#### Scenario: Очистка неиспользуемых образов
- **WHEN** клиент вызывает `POST /images/prune`
- **THEN** агент удаляет образы без контейнеров и возвращает
  `SpaceReclaimed`.

### Requirement: Терминал в библиотеках и UI-слое
`DockerAPIKit` MUST давать потоковую сессию терминала (stdin, вывод,
resize, закрытие), а `EngineController` — публичные методы для интеграции
экрана терминала.

#### Scenario: Поток терминала
- **WHEN** UI вызывает `startTerminal` для контейнера
- **THEN** ввод уходит в процесс, вывод приходит замыканием, отмена
  закрывает exec и процесс завершается.
