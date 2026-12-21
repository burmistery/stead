# Дизайн: нативный свайп-удаление в форме приложения

- Прежний `SwipeDeleteRow` (`RunOptions.swift`) — `ZStack(alignment: .trailing)`
  с красной кнопкой 96 pt, `simultaneousGesture(DragGesture(minimumDistance:
  12))`, `.offset(x:)`, порогами `revealWidth * 0.45` / `1.45` и
  `PageSwipeDragLock.shared.isDraggingItem` — удалён целиком вместе с
  комментарием; других его использований не было.
- `ContainerFormScreen.body`: `ScrollView { VStack(spacing: 0) }` →
  `List` с `.listStyle(.insetGrouped)`, `.scrollContentBackground(.hidden)`,
  `.steadScreenBackground()`, `.contentMargins(.bottom, 24, for: .scrollContent)`
  (образец — `RegistriesScreen`). Секции: шапка редактирования (при `isEdit`),
  `formFields` («Приложение» + «Данные» + «Переменные и команда» + кнопка
  «Расширенные настройки»), `advancedFields`, ошибка, прогресс образа,
  `DeleteAppRow`.
- `cardRow(divider:content:)` — обёртка строки: `VStack(spacing: 0)` из
  необязательного `ListDivider()` и содержимого с внутренними полями 14/10,
  плюс `.listRowInsets(EdgeInsets())`, `.listRowBackground(SteadColors.card)`,
  `.listRowSeparator(.hidden)`. Геометрия строк совпадает с прежними
  карточками, разделитель остаётся свой (`ListDivider`).
- Заголовки секций — `formSectionHeader(_:)`: `Text` 13 medium
  `SteadColors.label2`, `.textCase(nil)`; адрес подключения — footer секции
  «Приложение» (`addressFooter`).
- Свайп-удаление — модификатор строки:
  `.swipeActions(edge: .trailing, allowsFullSwipe: true)` +
  `Button(role: .destructive) { withAnimation { … removeAll { $0.id == item.id } }; Haptics.tap() } label: { Text(loc("Удалить")) }`.
  Текстовая метка, а не `Label`, чтобы в системной кнопке всегда было слово
  «Удалить». Применяется к строкам `extraPorts`, томов (`option == .volumes`)
  и остальных `advItems`.
- Вынесены в отдельные свойства для `List`: `protocolRow`, `lanAccessRow`,
  `autoStartRow`, `addFolderRow`, `advancedToggleRow`, `addParameterRow`,
  `pasteRunButton`, `errorBlock(_:)`, `imageProgressBlock`; `editHeader`
  больше не навешивает `.steadCard()` (фон даёт `listRowBackground`).
- `DeleteAppRow` получил `showsCard: Bool = true`: в `List` карточку рисует
  сам список, в деталях приложения вид не изменился.
- Так как жесты внутри `List` обрабатывает сама система, свайп вкладок
  (`PageSwipeDragLock`) и свайп-назад от края со строк формы больше не
  конфликтуют; отдельная блокировка блоков страниц для формы не нужна.
- Проверка: `make build` (без `warning:`), `make test-fast`; на телефоне
  владелец проверяет свайп на строке, полный свайп, добавление/удаление
  параметра и прокрутку формы с клавиатурой.
