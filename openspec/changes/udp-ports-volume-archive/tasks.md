# Задачи: udp-ports-volume-archive

- [x] 1. Требования: `ui-requirements.md` §1.92, §1.93, §2.42, §2.43, матрица §3
- [x] 2. Форма: кнопка TCP/UDP в основной строке порта и в дополнительных портах,
      протокол в `PortMapping.protocol` при создании/редактировании/загрузке,
      подсказки `port`/`extraports`, `en.lproj`
- [x] 3. `make build` без `warning:`
- [x] 4. `dev` (§2.42): `udp` в `ContainerPortRules`, `createContainer` без
      жёсткого `tcp`, expose `53/udp`, гость/формат/тесты
- [x] 5. `dev` (§2.43): `exportVolumeArchive(name:)` и
      `importVolumeArchive(from:name:)` + тесты
- [x] 6. SwiftUI «Тома»: «Экспортировать том» в меню плитки, пункты «Новый том» /
      «Импортировать том из файла» в меню «…» шапки (и «+» как раньше),
      fileImporter, share sheet, тост/баннеры; `hostPorts` игнорирует UDP-порт
- [x] 7. `designer`: кнопка TCP/UDP в `s-create`/`s-edit`, тексты подсказок;
      `s-volumes` — пункт экспорта и меню «…» шапки; шляпка папки 50% и темнее
- [ ] 8. Проверка на iPhone: создание с `-p 8080:53/udp`, отображение в деталях;
      экспорт тома и импорт архива в новый том
