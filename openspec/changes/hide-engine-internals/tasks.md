# Задачи: скрыть внутренние детали в UI

- [x] `ui-requirements.md`: §1.50 (тексты UI и макета) и §2.34 (тексты бэкенда, `Info.plist`)
- [x] OpenSpec change `hide-engine-internals`: валидный change и задачи
- [ ] `designer`: обновить `docs/design/stead-ui.html` и `ui-concept.md` — убрать Docker, ВМ, Linux, контейнер, Docker Hub, docker run с экранов, кроме «О программе»
- [x] SwiftUI и локализация: экраны, подписи, диалоги, справка, `InfoPlist.strings`, en-ключи
- [x] `EngineController`: пользовательские статусы, ошибки, `operationStage`, `containerLogsText`, кнопки включения/выключения
- [x] Бэкенд (dev): `EngineStatus`, `RegistryAccounts`, `DockerErrorText`, `DockerClient`, `RegistryClient/Auth`, `Info.template.plist`, пользовательские строки `SteadCore` (`ContainerReadiness`, `ContainerStartFlow`, `ContainerRecipe`, `ContainerRunOptions`, `LocalVolumes`, `LocalStore`, `DockerHubCatalog`, `RestoreResume`, `StateDisk`, `LocalLogStore`); тесты обновлены и дополнены; на устройстве не проверено
- [ ] Проверка: `FORCE=1 ./scripts/ios.sh build` без предупреждений, `./scripts/test.sh --fast`, `openspec validate hide-engine-internals --strict --no-interactive`, `node --check` + `mockup-audit.py`
- [ ] Проверка на iPhone: на всех экранах, кроме «О программе», нет Docker/ВМ/QEMU/Linux/Alpine/containerd/контейнер/Docker Hub/docker.io/docker run
