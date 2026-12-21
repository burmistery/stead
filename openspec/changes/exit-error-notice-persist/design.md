# Design

- `ExitNoticeStore` — `@MainActor ObservableObject` с `@Published private(set) var notices: [String: Notice]`, `Notice { code, acknowledged, at }`, персистентность в `UserDefaults` ключом `stead.exitErrorNotices.v1` (JSON-словарь). Методы:
  - `apply(exited:running:)` — снимает уведомления с работающих, добавляет новые для появившихся ненулевых выходов; существующие (в том числе acknowledged) не перетирает и не удаляет, если строка временно пропала из Docker.
  - `acknowledge(_:code:)` — ставит `acknowledged = true` (или создаёт подтверждённую запись с кодом при открытии настроек, если корневой экран ещё не успел записать).
  - `resolve(_:)` — удаляет уведомление при запуске приложения.
- `AppsScreen.exitObservation` (`[id: exitCode]` + running `[id]`) вычисляется из `controller.containerRows`/`appItem`; `.onAppear` и `.onChange(of: exitObservation)` вызывают `apply`. `AppBlockView` и `GroupBlockView` держат `@StateObject exitNotices = ExitNoticeStore.shared`, чтобы перерисовать индикатор после подтверждения.
- `AppDetailScreen` на `.onAppear` подтверждает ошибку; `content` показывает `statusBanner` при `exitErrorCodeForBanner != nil`, а `statusBanner` берёт код из `exitErrorCodeForBanner` (текущий статус или сохранённое уведомление). `appLaunchPhase` использует `hasUnseenExitError`.
- `RecentErrorStopStore.markManualStart` дополнительно вызывает `resolve(ids)` — единая точка для всех запусков из UI.
- Побочный эффект: в `UserDefaults` остаются записи для удалённых приложений; они не показываются (нет строки) и не растут заметно; очистка при удалении не требуется для поведения.

## Risks

- На устройстве нужно проверить переходы: выход с кодом ≠0 → красная точка; ожидание обновления/выключение ядра → точка не гаснет; открытие настроек → точка в списке гаснет, баннер остаётся; запуск → ошибка снимается, новый выход снова красит.
- `exitObservation` пересчитывается на каждый публикейт контроллера; список приложений обычно десятки элементов, накладные расходы малы.
