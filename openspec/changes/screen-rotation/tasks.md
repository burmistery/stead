# Задачи

- [x] Требования: `docs/design/ui-requirements.md` §1.95 (поведение) и §2.44 (задача dev на Info.plist).
- [x] `App/Support/Info.template.plist` (dev, `02f9520`): `Portrait` + `LandscapeLeft` + `LandscapeRight`; в собранном `.app/Info.plist` — три ориентации, `~ipad` не тронут.
- [x] `App/Sources/Stead/ContentView.swift` (`MainTabs`): ограничить ширину островка вкладок (`maxWidth: 340`), чтобы в ландшафте не растягивался.
- [x] Макет: `docs/design/ui-concept.md` §5.58 — примечание об адаптации в альбомной ориентации (сетка, островок), без новых экранов (сделано `designer`, коммит `31de3fb`).
- [x] Сетка плиток после поворота: ширина из `GeometryReader` корня (`AppsScreen.content(gridWidth:)`, `GroupFolderView.content(gridWidth:)`), без `@State`/`PreferenceKey` — после возврата в портрет колонки снова портретные (коммит `1a094e6`).
- [x] Кнопка «назад» на iOS 26 в ландшафте: системная подпись «Back» обрезалась до `:k` — заменена на стрелку `chevron.left` (`steadChevronBack()` в `SteadComponents.swift` + `InteractivePopEnabler`), как `back iconback` в макете.
- [x] `make build` без предупреждений.
- [ ] Проверка на iPhone: поворот в ландшафт и обратно на всех вкладках, сетка плиток, островок по центру, форма/терминал/журнал/браузер, открытый подраздел не сбрасывается.
- [ ] Сборка `.ipa` и установка на iPhone — через `./scripts/stead-install-gate.sh --run make install` после ответа `dev` и завершения работ.
