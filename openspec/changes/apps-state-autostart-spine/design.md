# Решения

- `AppLaunchPhase`: `.starting` (оранжевое мигание; `startingContainerIDs` или скачивание образа), `.waiting` (контейнер running, readiness `.starting` → зелёное мигание), `.ready` (readiness `.ready` или приложение без TCP-порта и running с dockerID — терминал доступен), `.failed` (`hasError`/`.unhealthy`/неизвестный порт при наличии порта), `.off`.
- `StatusDot(pulse:)` — плавное затухание масштаба и прозрачности 0.8 с `repeatForever(autoreverses: true)`; при `pulse == false` анимация снимается. Остановка — сплошной оранжевый.
- Автозапуск: поле `autoStart` в модели и логика старта при открытии Stead — зона `dev` (§2.38); UI — `@State autoStart = false` в форме, строка «Автозапуск» с `Toggle` и `?`-подсказкой только в режиме редактирования; в `editContainer` передаётся `updated.autoStart`.
- Папка: полоска — `UnevenRoundedRectangle` 6 pt под шляпкой внутри `GroupBlockView.background`, цвет `tintColor` с градиентом 0.82→0.34, светлая кромка и тень.
