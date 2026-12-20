# Решения: интерактивный сдвиг вкладок

- Используем системный `TabView(selection:)` с `.tabViewStyle(.page(indexDisplayMode: .never))` — он даёт интерактивное перетаскивание страниц пальцем, доводку по инерции и корректную работу с вложенными вертикальными и горизонтальными прокрутками.
- `pageSelection` (сеттер `TabView` при завершении свайпа) меняет `tab`, инкрементит `resetToken` и даёт `Haptics.tap()`; не вызывает `withAnimation`, чтобы не накладываться на собственную анимацию `TabView`.
- `animatedTab` (кнопки панели и перетаскивание «капли») оборачивает смену `tab` в `withAnimation(.spring(response: 0.38, dampingFraction: 0.88))` — сдвиг окна по кнопке; `resetToken` и haptic остаются как были.
- `safeAreaPadding(.bottom, tabBarHidden ? 0 : 96)` навешивается на `TabView`; `.onPreferenceChange(TabBarHiddenKey.self)` остаётся для скрытия панели на терминале. Ручной `DragGesture`-жест экрана удалён.
