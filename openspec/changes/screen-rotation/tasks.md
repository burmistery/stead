# Задачи

- [x] Требования: `docs/design/ui-requirements.md` §1.95 (поведение) и §2.44 (задача dev на Info.plist).
- [ ] `App/Support/Info.template.plist` (dev): добавить `UIInterfaceOrientationLandscapeLeft` и `UIInterfaceOrientationLandscapeRight` в `UISupportedInterfaceOrientations`, проверить собранный `.app/Info.plist`.
- [x] `App/Sources/Stead/ContentView.swift` (`MainTabs`): ограничить ширину островка вкладок (`maxWidth: 340`), чтобы в ландшафте не растягивался.
- [x] Макет: `docs/design/ui-concept.md` §5.58 — примечание об адаптации в альбомной ориентации (сетка, островок), без новых экранов (сделано `designer`, коммит `31de3fb`).
- [x] `make build` без предупреждений.
- [ ] Проверка на iPhone: поворот в ландшафт и обратно на всех вкладках, сетка плиток, островок по центру, форма/терминал/журнал/браузер, открытый подраздел не сбрасывается.
- [ ] Сборка `.ipa` и установка на iPhone — через `./scripts/stead-install-gate.sh --run make install` после ответа `dev` и завершения работ.
