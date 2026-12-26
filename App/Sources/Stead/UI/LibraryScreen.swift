import SwiftUI
import SteadCore
import DockerAPIKit

// Вкладка «Библиотека» (макет `s-library`): поиск по настоящему каталогу
// Docker Hub, «Реестры и входы» и выпадающий список установленных образов.
// Сборка из Dockerfile убрана из v1 (вернём в v2) — «+» здесь нет.
// Никаких «готовых приложений» из макета: карточки каталога приходят из
// Docker Hub, установленные образы — из хранилища устройства и гостевого Docker.

struct LibraryScreen: View {
    @EnvironmentObject private var controller: EngineController
    @Binding var tab: SteadTab
    var resetToken: Int = 0
    @State private var path: [AppRoute] = []
    @State private var query = ""
    @State private var showInstalled = false
    @State private var categoryID = ""
    @State private var selectedRepo: CatalogRepository?
    @State private var pendingImageDelete: String?
    @State private var selectingImages = false
    @State private var selectedImageIDs: Set<String> = []
    @State private var pendingBulkImageDelete = false
    @State private var hiddenImageIDs: Set<String> = []
    @State private var sheetBrowser: BrowserTarget?
    @FocusState private var searchFocused: Bool
    @State private var searchFrame: CGRect = .null
    @State private var sort: LibrarySort = .downloads
    @State private var scrollToTopToken = 0

    private enum LibrarySort: String, CaseIterable, Hashable {
        case downloads, stars, name

        var title: String {
            switch self {
            case .downloads: return loc("По загрузкам")
            case .stars: return loc("По звёздам")
            case .name: return loc("По названию")
            }
        }
    }

    private var installed: [ImageRow] {
        controller.imageRows.filter {
            ($0.inStore || $0.inDocker) && !hiddenImageIDs.contains($0.id)
        }
    }

    /// Образы, доступные для отметки в режиме выбора (то, что видно в
    /// «Только установленные»).
    private var imageSelectionCandidates: [ImageRow] {
        showInstalled ? installedMatches : installed
    }

    private var allImagesSelected: Bool {
        let ids = Set(imageSelectionCandidates.map(\.id))
        return !ids.isEmpty && ids.isSubset(of: selectedImageIDs)
    }

    private func toggleImageSelection(_ id: String) {
        if selectedImageIDs.contains(id) {
            selectedImageIDs.remove(id)
        } else {
            selectedImageIDs.insert(id)
        }
        Haptics.tap()
    }

    private func exitImageSelection() {
        selectingImages = false
        selectedImageIDs = []
    }

    private func toggleSelectAllImages() {
        let ids = Set(imageSelectionCandidates.map(\.id))
        if allImagesSelected {
            selectedImageIDs = []
        } else {
            selectedImageIDs = ids
        }
        Haptics.tap()
    }

    /// Удаление выбранных образов: строки скрываются сразу, удаление идёт
    /// одним пакетом на бэкенде (`removeImages`), ошибки показываются баннером;
    /// неудалённое возвращается в список.
    private func deleteSelectedImages() {
        pendingBulkImageDelete = false
        let rows = imageSelectionCandidates.filter { selectedImageIDs.contains($0.id) }
        guard !rows.isEmpty else { exitImageSelection(); return }
        let ids = Set(rows.map(\.id))
        hiddenImageIDs.formUnion(ids)
        exitImageSelection()
        Haptics.tap()
        Task { @MainActor in
            let error = await controller.removeImages(rows)
            hiddenImageIDs.subtract(ids)
            if let error, !error.isEmpty {
                controller.operationError = error
            }
        }
    }

    private var needle: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Текст запроса без тега и дайджеста: Docker Hub не находит `traefik:latest`
    /// по имени, поэтому ищем репозиторий `traefik`, а тег применим в карточке.
    private var searchTerm: String {
        var text = trimmedQuery
        if let at = text.firstIndex(of: "@") {
            text = String(text[..<at])
        }
        if let colon = text.lastIndex(of: ":"),
           colon > (text.lastIndex(of: "/") ?? text.startIndex) {
            text = String(text[..<colon])
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var searchNeedle: String {
        searchTerm.lowercased()
    }

    private var isSearchMode: Bool {
        searchFocused || !needle.isEmpty
    }

    private func categoryAllowed(_ category: CatalogCategory) -> Bool {
        let key = (category.id + " " + category.title + " " + category.query).lowercased()
        return !key.contains("sbx") && !key.contains("sandbox") && !key.contains("compose")
    }

    /// Только docker-образы: sandbox-наборы (`sbx/…`) и compose-типы не
    /// показываем ни в категориях, ни в поиске.
    private func isDockerImage(_ repo: CatalogRepository) -> Bool {
        let ref = repo.reference.lowercased()
        let namespace = repo.namespace.lowercased()
        if namespace == "sbx" || ref.hasPrefix("sbx/") || ref == "sbx" { return false }
        if ref.contains("compose") && namespace == "docker" { return false }
        return true
    }

    private func sortedRepositories(_ list: [CatalogRepository]) -> [CatalogRepository] {
        list.sorted { left, right in
            switch sort {
            case .downloads:
                if left.pullCount != right.pullCount { return left.pullCount > right.pullCount }
                if left.starCount != right.starCount { return left.starCount > right.starCount }
                return left.reference < right.reference
            case .stars:
                if left.starCount != right.starCount { return left.starCount > right.starCount }
                if left.pullCount != right.pullCount { return left.pullCount > right.pullCount }
                return left.reference < right.reference
            case .name:
                return left.reference.localizedCaseInsensitiveCompare(right.reference) == .orderedAscending
            }
        }
    }

    private var allCachedRepositories: [CatalogRepository] {
        var seen = Set<String>()
        var result: [CatalogRepository] = []
        for list in controller.catalogRepositories.values {
            for repo in list where isDockerImage(repo) && seen.insert(repo.reference).inserted {
                result.append(repo)
            }
        }
        return sortedRepositories(result)
    }

    private var popularRepositories: [CatalogRepository] {
        allCachedRepositories
    }

    /// Локальные частичные совпадения по уже известным репозиториям каталога:
    /// Docker Hub API по запросу вроде `it-` возвращает 0, но совпадение по
    /// подстроке должно работать (без опечаток).
    private var localPartialMatches: [CatalogRepository] {
        guard !needle.isEmpty else { return [] }
        return allCachedRepositories.filter { repo in
            repo.reference.lowercased().contains(searchNeedle)
        }
    }

    private var searchRepositories: [CatalogRepository] {
        guard searchResultsMatchQuery else {
            return sortedRepositories(localPartialMatches)
        }
        let raw = controller.catalogSearchResults
        let bounds = controller.catalogSearchPageBoundaries
        var seen = Set<String>()
        var merged: [CatalogRepository] = []
        func appendChunk(_ list: [CatalogRepository], withLocal: Bool) {
            var chunk = list
            if withLocal { chunk += localPartialMatches }
            let ordered = sortedRepositories(chunk).filter {
                isDockerImage($0) && $0.reference.lowercased().contains(searchNeedle)
            }
            for repo in ordered {
                if seen.insert(ImageNameMatch.normalize(repo.reference)).inserted {
                    merged.append(repo)
                }
            }
        }
        if bounds.isEmpty {
            appendChunk(raw, withLocal: true)
        } else {
            var start = 0
            var first = true
            for rawEnd in bounds {
                let end = min(max(rawEnd, start), raw.count)
                if end > start {
                    appendChunk(Array(raw[start..<end]), withLocal: first)
                    first = false
                }
                start = end
            }
            if start < raw.count {
                appendChunk(Array(raw[start...]), withLocal: first)
                first = false
            }
            if first {
                appendChunk([], withLocal: true)
            }
        }
        return merged
    }

    private var displayedHub: [CatalogRepository] {
        if showInstalled { return [] }
        if !needle.isEmpty { return searchRepositories }
        if isSearchMode { return popularRepositories }
        let raw = controller.catalogRepositories[categoryID] ?? []
        let ordered = sortedPages(
            raw,
            boundaries: controller.catalogPageBoundaries[categoryID] ?? []
        )
        return ordered.filter(isDockerImage)
    }

    /// Сортировать каждую загруженную страницу отдельно: новые карточки
    /// дописываются вниз и не переставляют уже показанные (иначе при
    /// догрузке страницы поиска с большими pullCount список прыгал вверх).
    private func sortedPages(
        _ list: [CatalogRepository],
        boundaries: [Int]
    ) -> [CatalogRepository] {
        guard !boundaries.isEmpty else { return sortedRepositories(list) }
        var ordered: [CatalogRepository] = []
        var start = 0
        for rawEnd in boundaries {
            let end = min(max(rawEnd, start), list.count)
            if end > start {
                ordered.append(contentsOf: sortedRepositories(Array(list[start..<end])))
            }
            start = end
        }
        if start < list.count {
            ordered.append(contentsOf: sortedRepositories(Array(list[start...])))
        }
        return ordered
    }

    /// Скачанные образы, подходящие под поиск (без учёта галки).
    private var installedMatches: [ImageRow] {
        let matched = installed.filter {
            searchNeedle.isEmpty || $0.reference.lowercased().contains(searchNeedle)
        }
        switch sort {
        case .name:
            return matched.sorted { $0.reference.localizedCaseInsensitiveCompare($1.reference) == .orderedAscending }
        default:
            return matched.sorted {
                let left = (Int($0.sizeBytes), $0.reference)
                let right = (Int($1.sizeBytes), $1.reference)
                if left.0 != right.0 { return left.0 > right.0 }
                return left.1.localizedCaseInsensitiveCompare(right.1) == .orderedAscending
            }
        }
    }

    /// Установленные образы, которых нет среди результатов выдачи.
    private var installedFallback: [ImageRow] {
        let hub = Set(displayedHub.map { ImageNameMatch.normalize($0.reference) })
        return installedMatches.filter { !hub.contains(ImageNameMatch.normalize($0.reference)) }
    }

    /// Результаты поиска уже относятся к введённому запросу (не старые и не в процессе).
    private var searchResultsMatchQuery: Bool {
        !controller.catalogSearchLoading && searchTerm == controller.catalogSearchQuery
    }

    /// Ошибка поиска только для текущего введённого запроса.
    private var searchError: String? {
        searchResultsMatchQuery ? controller.catalogSearchError : nil
    }

    private var isSearchingHub: Bool {
        !needle.isEmpty && !showInstalled && (controller.catalogSearchLoading || !searchResultsMatchQuery)
    }

    // MARK: Подгрузка следующих страниц Библиотеки

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Поиск по непустому запросу, и результаты уже относятся к этому запросу.
    private var isSearchPaging: Bool {
        !showInstalled && !needle.isEmpty && searchTerm == controller.catalogSearchQuery
    }

    /// Обычный список категории (не поиск, не пустой фокус в поиске).
    private var isCategoryPaging: Bool {
        !showInstalled && needle.isEmpty && !isSearchMode
    }

    private var activeHasMore: Bool {
        if isSearchPaging { return controller.catalogSearchHasMore }
        if isCategoryPaging { return controller.catalogHasMore[categoryID] ?? false }
        return false
    }

    private var activeLoadingMore: Bool {
        if isSearchPaging { return controller.catalogSearchLoadingMore }
        if isCategoryPaging { return controller.catalogLoadingMore }
        return false
    }

    private var activeMoreError: String? {
        if isSearchPaging { return controller.catalogSearchMoreError }
        if isCategoryPaging { return controller.catalogMoreError }
        return nil
    }

    private var showsLoadMoreFooter: Bool {
        guard !showInstalled else { return false }
        if activeLoadingMore { return true }
        if let error = activeMoreError, !error.isEmpty { return true }
        return false
    }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    Color.clear
                        .frame(height: 0)
                        .id("libraryTop")
                    header
                    if showsOperationBanner {
                        operationBanner
                    }
                    searchBar
                        .padding(.top, 10)
                    Toggle(isOn: $showInstalled) {
                        Text("Только установленные")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(SteadColors.label2)
                    }
                    .tint(SteadColors.blue)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .steadCard()
                    .padding(.top, 10)

                    if let error = controller.operationError, !error.isEmpty, !showsOperationBanner {
                        HStack(alignment: .top, spacing: 10) {
                            Text(loc(error))
                                .font(SteadFont.caption)
                                .foregroundStyle(SteadColors.red)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Button {
                                controller.clearOperationError()
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(SteadColors.label2)
                                    .frame(width: 28, height: 28)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(loc("Скрыть"))
                        }
                        .padding(.top, 10)
                    }

                    catalogSection
                }
                .padding(.horizontal, SteadMetrics.screenPadding)
                .padding(.bottom, selectingImages ? 190 : 132)
            }
            .scrollIndicators(.hidden)
            .steadScreenBackground()
            .steadHideTopEdgeEffect()
            .background(
                OutsideTapDismiss(
                    isEnabled: tab == .library && searchFocused,
                    ignoringFrame: searchFrame
                ) {
                    searchFocused = false
                }
            )
            .confirmationDialog(
                loc("Удалить образ?"),
                isPresented: Binding(
                    get: { pendingImageDelete != nil },
                    set: { if !$0 { pendingImageDelete = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button(loc("Удалить"), role: .destructive) {
                    guard let reference = pendingImageDelete else { return }
                    pendingImageDelete = nil
                    Task { @MainActor in
                        _ = await controller.removeImage(reference: reference)
                    }
                }
                Button(loc("Отмена"), role: .cancel) { pendingImageDelete = nil }
            } message: {
                Text(loc("Приложения, созданные из образа, останутся. Образ можно скачать заново."))
            }
            .confirmationDialog(
                loc("Удалить выбранное?"),
                isPresented: $pendingBulkImageDelete,
                titleVisibility: .visible
            ) {
                Button(loc("Удалить (%lld)", selectedImageIDs.count), role: .destructive) {
                    deleteSelectedImages()
                }
                Button(loc("Отмена"), role: .cancel) {}
            } message: {
                Text(loc("Приложения, созданные из образов, останутся. Образы можно скачать заново."))
            }
            .overlay(alignment: .bottom) {
                if selectingImages {
                    imageSelectionBar
                        .padding(.horizontal, 16)
                        .padding(.bottom, 96)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .onChange(of: scrollToTopToken) { _, _ in
                withAnimation(.easeInOut(duration: 0.2)) {
                    proxy.scrollTo("libraryTop", anchor: .top)
                }
            }
            .onScrollGeometryChange(for: Bool.self) { geometry in
                // Следующая страница грузится только когда пользователь докрутил
                // до низа; после добавления страницы список становится выше,
                // поэтому автоподряд идущих страниц без прокрутки не будет.
                let remaining = geometry.contentSize.height - geometry.visibleRect.maxY
                return geometry.contentSize.height > geometry.visibleRect.height + 120
                    && remaining <= 420
            } action: { wasNearBottom, isNearBottom in
                if isNearBottom && !wasNearBottom {
                    loadMoreIfNeeded()
                }
            }
            .safeAreaPadding(.top, 8)
            .navigationDestination(for: AppRoute.self) { route in
                switch route {
                case .create(let image, let name):
                    ContainerFormScreen(mode: .create(image: image, name: name), path: $path)
                case .imageDetail(let reference):
                    ImageDetailScreen(reference: reference, path: $path)
                case .detail(let id):
                    AppDetailScreen(itemID: id, path: $path)
                case .edit(let id):
                    ContainerFormScreen(mode: .edit(localID: id), path: $path)
                case .engineSettings:
                    EngineSettingsScreen(path: $path)
                case .engineLog:
                    EngineLogScreen()
                case .registries:
                    RegistriesScreen(path: $path)
                case .registry(let host):
                    RegistryFormScreen(path: $path, existingDisplayHost: host)
                case .about:
                    AboutScreen()
                case .terminal(let id):
                    TerminalScreen(itemID: id, path: $path)
                case .group(let name):
                    GroupScreen(groupName: name, path: $path)
                case .cloneGroup(let name):
                    CloneGroupScreen(groupName: name, path: $path)
                case .cloneItem(let id):
                    CloneContainerScreen(itemID: id, path: $path)
                case .volumes:
                    VolumesScreen(path: $path)
                case .volumeFiles(let volume, let directory):
                    VolumeFilesScreen(volume: volume, path: directory, pathStack: $path)
                case .volumeEdit(let volume, let file):
                    VolumeEditorScreen(volume: volume, path: file, pathStack: $path)
                }
            }
            .sheet(isPresented: $controller.containerLogsVisible, onDismiss: {
                controller.stopContainerLogs()
            }) {
                ContainerLogsSheet().environmentObject(controller)
            }
            .sheet(item: $selectedRepo) { repo in
                CatalogImageSheet(
                    repo: repo,
                    installed: installed.contains { ImageNameMatch.same($0.reference, repo.reference) },
                    onCreate: { target in
                        selectedRepo = nil
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            path.append(.create(image: target, name: ""))
                        }
                    },
                    onOpenHub: { url in sheetBrowser = BrowserTarget(url: url) }
                )
                .environmentObject(controller)
                .fullScreenCover(item: $sheetBrowser) { target in
                    InAppBrowserSheet(target: target)
                }
            }
            .task(id: "\(needle)|\(showInstalled)") {
                guard !needle.isEmpty, !showInstalled else { return }
                try? await Task.sleep(nanoseconds: 350_000_000)
                guard !Task.isCancelled else { return }
                await controller.searchCatalog(query: searchTerm)
                // Одна автоматическая повторная попытка при сетевом сбое,
                // чтобы короткий обрыв не выглядел как «ничего не найдено».
                if controller.catalogSearchError != nil,
                   controller.catalogSearchResults.isEmpty,
                   !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 600_000_000)
                    guard !Task.isCancelled else { return }
                    await controller.searchCatalog(query: searchTerm, refresh: true)
                }
            }
            .task {
                await controller.loadCachedCatalog()
                // Старый catalog-cache.json хранил категории по алфавиту и
                // старые результаты поиска. После обновления один раз берём
                // свежий порядок Docker Hub; при офлайне повторим позже.
                let orderKey = "stead.catalogOrderCache.v2"
                if !UserDefaults.standard.bool(forKey: orderKey) {
                    await controller.loadCatalogCategories(refresh: true)
                    if controller.catalogError == nil {
                        UserDefaults.standard.set(true, forKey: orderKey)
                    }
                } else if controller.catalogCategories.isEmpty {
                    await controller.loadCatalogCategories()
                }
                let categories = controller.catalogCategories.filter(categoryAllowed)
                if categoryID.isEmpty || !categories.contains(where: { $0.id == categoryID }) {
                    categoryID = categories.first?.id ?? ""
                }
                if !categoryID.isEmpty, (controller.catalogRepositories[categoryID] ?? []).isEmpty {
                    await controller.loadCatalog(categoryID: categoryID)
                }
            }
            .onChange(of: tab) { _, newValue in
                if newValue != .library { searchFocused = false }
                if newValue == .library, controller.operationError != nil,
                   controller.imageDownloadReference == nil {
                    controller.clearOperationError()
                }
            }
            .onChange(of: query) { _, _ in
                if controller.operationError != nil, controller.imageDownloadReference == nil {
                    controller.clearOperationError()
                }
            }
            .pageSwipeAllowed(path.isEmpty, for: .library)
            .onChange(of: resetToken) { _, _ in
                withTransaction(Transaction(animation: nil)) { path.removeAll() }
                query = ""
                searchFocused = false
                selectedRepo = nil
                sheetBrowser = nil
                showInstalled = false
                exitImageSelection()
                scrollToTopToken += 1
            }
            .onChange(of: showInstalled) { _, installedOnly in
                if !installedOnly { exitImageSelection() }
            }
            .onChange(of: controller.catalogCategories) { _, categories in
                guard categoryID.isEmpty || !categories.contains(where: { $0.id == categoryID }) else { return }
                guard let first = categories.filter(categoryAllowed).first else { return }
                categoryID = first.id
                Task { await controller.loadCatalog(categoryID: first.id) }
            }
            }
        }
    }

    // MARK: Поиск

    private var searchBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 9) {
                Image(systemName: Glyph.search.systemName)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(SteadColors.label2)
                TextField(
                    "",
                    text: $query,
                    prompt: Text("Поиск в библиотеке").foregroundStyle(SteadColors.label2)
                )
                    .font(.system(size: 16))
                    .foregroundStyle(SteadColors.label)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($searchFocused)
                    .submitLabel(.search)
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: Glyph.x.systemName)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(SteadColors.label3)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Очистить поиск")
                }
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 11)
            .background(SteadColors.searchField, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(
                        Color.dynamic(dark: Color.white.opacity(0.08), light: Color.black.opacity(0.08)),
                        lineWidth: 0.6
                    )
            )
            .shadow(
                color: Color.dynamic(dark: .clear, light: .black.opacity(0.05)),
                radius: 5,
                y: 2
            )
            if isSearchMode {
                Button("Отмена") {
                    query = ""
                    searchFocused = false
                }
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(SteadColors.blue)
                .buttonStyle(.plain)
                .fixedSize()
                .accessibilityLabel("Отменить поиск")
            }
        }
        .trackSearchRowFrame($searchFrame)
    }

    // MARK: Шапка

    private var header: some View {
        LargeHeader(title: "Библиотека", compact: true, subtitle: "Образы — из них вы создаёте свои приложения") {
            HStack(spacing: 8) {
                if selectingImages {
                    Button(loc("Отмена")) {
                        exitImageSelection()
                    }
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(SteadColors.blue)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(SteadColors.bg2, in: Capsule())
                } else {
                    if showInstalled && !installed.isEmpty {
                        Button(loc("Выбрать")) {
                            selectingImages = true
                            selectedImageIDs = []
                        }
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(SteadColors.label)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .glassPill(radius: 20)
                    }
                    Menu {
                        Picker("Сортировка", selection: $sort) {
                            ForEach(LibrarySort.allCases, id: \.self) { option in
                                Text(option.title).tag(option)
                            }
                        }
                    } label: {
                        Image(systemName: "arrow.up.arrow.down")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(SteadColors.label)
                            .frame(width: 40, height: 40)
                            .glassPill(radius: 20)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Сортировка")
                }
            }
            // Ширина панели действий не меняется при входе в выбор образов,
            // иначе подзаголовок шапки переносится по-разному.
            .frame(width: 136, alignment: .trailing)
        }
    }

    private var imageSelectionBar: some View {
        HStack(spacing: 8) {
            Text(loc("Выбрано: %lld", selectedImageIDs.count))
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(SteadColors.label)
            Spacer(minLength: 4)
            Button(allImagesSelected ? loc("Снять выбор") : loc("Выделить все")) {
                toggleSelectAllImages()
            }
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(SteadColors.label)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color.primary.opacity(0.08), in: Capsule())
            .disabled(imageSelectionCandidates.isEmpty)
            Button(loc("Удалить (%lld)", selectedImageIDs.count)) {
                pendingBulkImageDelete = true
            }
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(SteadColors.red.opacity(selectedImageIDs.isEmpty ? 0.45 : 1), in: Capsule())
            .disabled(selectedImageIDs.isEmpty)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .glassPill(radius: 22)
    }

    /// Идёт ли сейчас скачивание или распаковка образа и какая ссылка занята.
    private var activeDownloadReference: String? {
        if let reference = controller.imageDownloadReference, !reference.isEmpty {
            return reference
        }
        let stage = controller.operationStage
        for prefix in ["скачиваю ", "распаковываю "] where stage.hasPrefix(prefix) {
            let ref = String(stage.dropFirst(prefix.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !ref.isEmpty { return ref }
        }
        if stage == "готовлю образ на устройстве" || stage == "отменяю скачивание" {
            return controller.downloadingImageReferences.first
        }
        if controller.pullProgress != nil, let ref = controller.downloadingImageReferences.first {
            return ref
        }
        return nil
    }

    /// Ссылка образа, который сейчас распаковывается в госте/на устройстве.
    private var unpackingReference: String? {
        let stage = controller.operationStage
        let prefix = "распаковываю "
        if stage.hasPrefix(prefix) {
            let ref = String(stage.dropFirst(prefix.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !ref.isEmpty { return ref }
        }
        let status = controller.pullProgress?.statusText ?? ""
        if status.hasPrefix("распаковываю") || status.hasPrefix("слои скачаны") {
            return controller.imageDownloadReference ?? controller.downloadingImageReferences.first
        }
        return nil
    }

    private func shownReference(_ reference: String) -> String {
        let registry = registryLabel(for: reference)
        var shown = reference
        if registry != "Docker Hub" {
            let prefix = registry + "/"
            if shown.lowercased().hasPrefix(prefix.lowercased()) {
                shown = String(shown.dropFirst(prefix.count))
            }
        }
        return shown
    }

    private var showsOperationBanner: Bool {
        if activeDownloadReference != nil { return true }
        return controller.operationBusy && !isSearchMode
    }

    /// Человеческое название реестра по каноническому хосту.
    private func displayRegistry(_ host: String) -> String {
        let lower = host.lowercased()
        if lower == RegistryPriority.dockerHubHost.lowercased()
            || lower == "docker.io"
            || lower == "index.docker.io"
            || lower == "registry.hub.docker.com" {
            return "Docker Hub"
        }
        return host
    }

    /// Название реестра для сообщения о скачивании: реальный хост, который
    /// нашёл движок (`imageDownloadRegistryHost`), иначе явный хост из ссылки,
    /// иначе Docker Hub.
    private func registryLabel(for reference: String) -> String {
        if controller.imageDownloadReference == nil || controller.imageDownloadReference == reference,
           let known = controller.imageDownloadRegistryHost?.trimmingCharacters(in: .whitespacesAndNewlines),
           !known.isEmpty {
            return displayRegistry(known)
        }
        let clean = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        let first = clean.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
            .first.map(String.init) ?? ""
        let hasHost = first.contains(".") || first.contains(":") || first == "localhost"
        guard hasHost else { return "Docker Hub" }
        return displayRegistry(first)
    }

    private func downloadTitle(for reference: String) -> String {
        let registry = registryLabel(for: reference)
        return loc("Скачиваю образ %@ из %@…", shownReference(reference), registry)
    }

    private func unpackingTitle(for reference: String) -> String {
        loc("Распаковываю образ %@…", shownReference(reference))
    }

    private var operationTitle: String {
        if let reference = unpackingReference {
            return unpackingTitle(for: reference)
        }
        if let reference = activeDownloadReference {
            return downloadTitle(for: reference)
        }
        if controller.operationStage == "отменяю скачивание" {
            return loc("Отменяю скачивание…")
        }
        return controller.operationStage.isEmpty ? loc("Работаю…") : controller.operationStageText
    }

    private var operationBanner: some View {
        let downloading = activeDownloadReference != nil
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(operationTitle)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(SteadColors.label)
                    .lineLimit(2)
                Spacer(minLength: 0)
                if downloading {
                    Button {
                        controller.cancelImageDownload()
                    } label: {
                        Text(loc("Отменить"))
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(SteadColors.blue)
                            .padding(.vertical, 6)
                            .padding(.horizontal, 8)
                    }
                    .buttonStyle(.plain)
                }
            }
            if let progress = controller.pullProgress {
                pullProgressBar(progress)
                if !progress.statusText.isEmpty {
                    Text(progress.statusText)
                        .font(SteadFont.small)
                        .foregroundStyle(SteadColors.label2)
                        .lineLimit(2)
                }
            } else if downloading {
                ProgressView()
                    .progressViewStyle(.linear)
                    .tint(SteadColors.blue)
            }
        }
        .padding(12)
        .steadCard()
        .padding(.top, 10)
    }

    /// Прогресс подготовки образа: при скачивании — байты, при распаковке —
    /// слои (байты уже скачаны); пока объём/слои ещё неизвестны, полоса без значения.
    @ViewBuilder
    private func pullProgressBar(_ progress: DockerPullProgress) -> some View {
        if unpackingReference != nil {
            let fraction = min(1, max(0, progress.fraction))
            ProgressView(value: fraction)
                .progressViewStyle(.linear)
                .tint(SteadColors.blue)
            HStack(spacing: 6) {
                if progress.layersKnown > 0 {
                    Text(loc("слоёв разложено: %lld из %lld", progress.layersDone, progress.layersKnown))
                }
                Spacer(minLength: 0)
                Text("\(Int((fraction * 100).rounded()))%")
            }
            .font(SteadFont.small)
            .foregroundStyle(SteadColors.label2)
        } else if progress.totalBytes > 0 {
            let fraction = min(1, max(0, progress.fraction))
            ProgressView(value: fraction)
                .progressViewStyle(.linear)
                .tint(SteadColors.blue)
            HStack(spacing: 6) {
                Text(loc("%@ из %@", SteadFormat.bytes(progress.downloadedBytes), SteadFormat.bytes(progress.totalBytes)))
                Spacer(minLength: 0)
                Text("\(Int((fraction * 100).rounded()))%")
            }
            .font(SteadFont.small)
            .foregroundStyle(SteadColors.label2)
        } else {
            ProgressView()
                .progressViewStyle(.linear)
                .tint(SteadColors.blue)
        }
    }

    // MARK: Каталог Docker Hub

    private var catalogSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !showInstalled && !isSearchMode {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(controller.catalogCategories.filter(categoryAllowed)) { category in
                            Button {
                                selectCategory(category.id)
                            } label: {
                                Text(category.title)
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .foregroundStyle(categoryID == category.id ? SteadColors.label : SteadColors.label2)
                                    .padding(.horizontal, 13)
                                    .padding(.vertical, 8)
                                    .background(
                                        categoryID == category.id ? Color.white.opacity(0.14) : SteadColors.bg2,
                                        in: Capsule()
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .padding(.top, 16)
                .pageSwipeBlockMarker(id: "library.categories")
            }

            let hub = displayedHub
            let installedOnly = showInstalled
            let downloaded = installedOnly ? installedMatches : (needle.isEmpty ? [] : installedFallback)
            let showDownloaded = !downloaded.isEmpty && (installedOnly || !needle.isEmpty)
            let loading = installedOnly ? false : (controller.catalogLoading || isSearchingHub)

            if installedOnly && downloaded.isEmpty {
                Text(needle.isEmpty ? loc("Нет установленных образов") : loc("Среди установленных ничего не найдено"))
                    .font(SteadFont.sub)
                    .foregroundStyle(SteadColors.label2)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 26)
            } else if !installedOnly, hub.isEmpty && !loading, !needle.isEmpty,
                      searchError?.isEmpty == false {
                searchErrorBanner
            } else if !installedOnly, controller.catalogOffline && hub.isEmpty && !showDownloaded && !loading {
                offlineBanner
            } else if !installedOnly, hub.isEmpty && loading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(needle.isEmpty
                         ? (isSearchMode ? loc("Загружаю популярные образы…") : loc("Загружаю Docker Hub…"))
                         : loc("Ищу на Docker Hub…"))
                        .font(SteadFont.sub)
                        .foregroundStyle(SteadColors.label2)
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 26)
            } else if !installedOnly, hub.isEmpty && !showDownloaded && needle.isEmpty && !isSearchMode {
                Text("На Docker Hub пусто")
                    .font(SteadFont.sub)
                    .foregroundStyle(SteadColors.label2)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 26)
            } else if !installedOnly, needle.isEmpty == false, hub.isEmpty, !loading,
                      searchError?.isEmpty != false {
                VStack(spacing: 3) {
                    Text(loc("Ничего не найдено"))
                        .font(SteadFont.sub)
                        .foregroundStyle(SteadColors.label2)
                    Text(loc("Попробуйте другое название"))
                        .font(SteadFont.caption)
                        .foregroundStyle(SteadColors.label3)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 22)
            }

            if !hub.isEmpty || showsLoadMoreFooter {
                LazyVStack(spacing: 10) {
                    ForEach(hub) { repo in
                        catalogCard(repo)
                    }
                    if showsLoadMoreFooter {
                        loadMoreFooter
                    }
                }
                .padding(.top, 12)
            }

            if showDownloaded {
                if !installedOnly {
                    PlainSectionLabel(text: "Установленные")
                        .padding(.top, 16)
                }
                VStack(spacing: 10) {
                    ForEach(downloaded) { row in
                        installedCard(row)
                    }
                }
                .padding(.top, installedOnly ? 12 : 6)
            }

            if !installedOnly && !needle.isEmpty && hub.isEmpty && downloaded.isEmpty && !loading
                && searchError?.isEmpty != false {
                customImageCard
                    .padding(.top, 12)
            }
        }
    }

    /// Подвал списка Библиотеки: невидимый сентинел для автодогрузки,
    /// индикатор загрузки следующей страницы или ошибка с «Повторить».
    @ViewBuilder
    private var loadMoreFooter: some View {
        if let error = activeMoreError, !error.isEmpty {
            VStack(spacing: 8) {
                Text(loc("Не удалось загрузить ещё"))
                    .font(SteadFont.caption)
                    .foregroundStyle(SteadColors.label2)
                    .multilineTextAlignment(.center)
                Button(loc("Повторить")) {
                    triggerLoadMore()
                }
                .buttonStyle(SoftSmallButtonStyle())
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
        } else if activeLoadingMore {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(loc("Загружаю ещё…"))
                    .font(SteadFont.caption)
                    .foregroundStyle(SteadColors.label2)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
        }
    }

    private func loadMoreIfNeeded() {
        guard activeHasMore, !activeLoadingMore else { return }
        guard activeMoreError == nil else { return }
        triggerLoadMore()
    }

    private func triggerLoadMore() {
        guard activeHasMore, !activeLoadingMore else { return }
        if isSearchPaging {
            Task { await controller.loadMoreCatalogSearch() }
        } else if isCategoryPaging, !categoryID.isEmpty {
            let id = categoryID
            Task { await controller.loadMoreCatalog(categoryID: id) }
        }
    }

    /// В поиске нет образа на Docker Hub — всё равно можно создать приложение
    /// из введённого образа (другой реестр, приватный или локальный образ).
    private var customImageCard: some View {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return Button {
            path.append(.create(image: trimmed, name: ""))
        } label: {
            HStack(spacing: 12) {
                GlyphTile(glyph: .plus, tint: .gray, size: .sm)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Создать из неизвестного образа")
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(SteadColors.label)
                    Text(trimmed)
                        .font(.system(size: 12.5, design: .monospaced))
                        .foregroundStyle(SteadColors.label2)
                        .lineLimit(2)
                        .minimumScaleFactor(0.75)
                }
                Spacer(minLength: 8)
                Image(systemName: Glyph.chev.systemName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(SteadColors.label3)
            }
            .padding(14)
            .steadCard()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!controller.canLocalOperate || controller.operationBusy)
    }

    /// Поиск не удался (сеть/ответ Hub): не молчим и даём повторить,
    /// чтобы ошибка не выглядела как «ничего не найдено».
    private var searchErrorBanner: some View {
        let error = searchError ?? ""
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 11) {
                Image(systemName: "wifi.slash")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(SteadColors.orange)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text(loc("Не удалось выполнить поиск"))
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(SteadColors.label)
                    Text(searchErrorSubtitle(error))
                        .font(.system(size: 13))
                        .foregroundStyle(SteadColors.label2)
                }
                Spacer(minLength: 0)
            }
            Button(loc("Повторить")) {
                Task { await controller.searchCatalog(query: searchTerm, refresh: true) }
            }
            .buttonStyle(SoftSmallButtonStyle())
        }
        .padding(14)
        .steadCard()
        .padding(.top, 12)
    }

    private func searchErrorSubtitle(_ error: String) -> String {
        let lower = error.lowercased()
        if lower.contains("429") || lower.contains("too many") {
            return loc("Docker Hub временно ограничил запросы. Попробуйте позже.")
        }
        if lower.contains("timeout") || lower.contains("timed out") || lower.contains("время") {
            return loc("Docker Hub не ответил вовремя. Попробуйте ещё раз.")
        }
        return loc("Проверьте подключение к интернету и попробуйте ещё раз.")
    }

    private var offlineBanner: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 11) {
                Image(systemName: "wifi.slash")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(SteadColors.orange)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Нет подключения к интернету")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(SteadColors.label)
                    Text("Docker Hub недоступен. Ваши приложения работают.")
                        .font(.system(size: 13))
                        .foregroundStyle(SteadColors.label2)
                }
                Spacer(minLength: 0)
            }
            Button("Повторить") {
                Task {
                    if !needle.isEmpty, !showInstalled {
                        await controller.searchCatalog(query: searchTerm, refresh: true)
                    } else if !categoryID.isEmpty {
                        await controller.loadCatalog(categoryID: categoryID, refresh: true)
                    }
                }
            }
            .buttonStyle(SoftSmallButtonStyle())
        }
        .padding(14)
        .steadCard()
        .padding(.top, 12)
    }

    private func catalogCard(_ repo: CatalogRepository) -> some View {
        let existingRow = installed.first { ImageNameMatch.same($0.reference, repo.reference) }
        let have = existingRow != nil
        let title = AppCatalog.nativeName(for: repo.reference)
        return HStack(spacing: 12) {
            GlyphTile(glyph: AppCatalog.glyph(for: repo.reference), tint: AppCatalog.tint(for: repo.reference), image: repo.reference)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundStyle(SteadColors.label)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Text(repo.reference)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(SteadColors.label3)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                if !repo.shortDescription.isEmpty {
                    Text(repo.shortDescription)
                        .font(.system(size: 13))
                        .foregroundStyle(SteadColors.label2)
                        .lineLimit(2)
                }
                Text(repoMeta(repo, installed: have))
                    .font(SteadFont.small)
                    .foregroundStyle(SteadColors.label3)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Button("Создать") {
                path.append(.create(image: repo.reference, name: ""))
            }
            .buttonStyle(SoftSmallButtonStyle())
            .disabled(!controller.canLocalOperate || controller.operationBusy)
        }
        .padding(14)
        .steadCard()
        .contentShape(Rectangle())
        .onTapGesture { selectedRepo = repo }
        .contextMenu {
            imageContextMenu(
                reference: repo.reference,
                installed: have,
                downloadReference: "\(repo.reference):latest",
                installedRowID: existingRow?.id
            )
        }
    }

    private func installedCard(_ row: ImageRow) -> some View {
        let title = AppCatalog.nativeName(for: row.reference)
        let selected = selectedImageIDs.contains(row.id)
        return HStack(spacing: 12) {
            Button {
                if selectingImages {
                    toggleImageSelection(row.id)
                } else {
                    path.append(.imageDetail(row.reference))
                }
            } label: {
                HStack(spacing: 12) {
                    if selectingImages {
                        imageSelectionCheck(selected)
                    }
                    GlyphTile(glyph: AppCatalog.glyph(for: row.reference), tint: AppCatalog.tint(for: row.reference), image: row.reference)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title)
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundStyle(SteadColors.label)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                        Text(row.reference)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(SteadColors.label3)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                        Text(loc("Установлен"))
                            .font(.system(size: 13))
                            .foregroundStyle(SteadColors.label2)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if !selectingImages {
                Button("Создать") {
                    path.append(.create(image: row.reference, name: ""))
                }
                .buttonStyle(SoftSmallButtonStyle())
                .disabled(!controller.canLocalOperate || controller.operationBusy)
                .fixedSize()
            }
        }
        .padding(14)
        .steadCard()
        .contextMenu {
            imageContextMenu(
                reference: row.reference,
                installed: true,
                downloadReference: row.reference,
                installedRowID: row.id
            )
        }
    }

    private func imageSelectionCheck(_ on: Bool) -> some View {
        ZStack {
            Circle().fill(on ? SteadColors.blue : Color.black.opacity(0.25))
            Circle().strokeBorder(Color.white.opacity(on ? 0.9 : 0.55), lineWidth: 1.5)
            if on {
                Image(systemName: Glyph.check.systemName)
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: 22, height: 22)
    }

    /// Меню долгого нажатия на образе: «Скачать» (для неустановленного),
    /// «Создать приложение», «Выбрать несколько» и «Удалить» (для скачанного).
    @ViewBuilder
    private func imageContextMenu(
        reference: String,
        installed: Bool,
        downloadReference: String,
        installedRowID: String? = nil
    ) -> some View {
        if !selectingImages {
            if !installed {
                Button {
                    controller.downloadImage(reference: downloadReference)
                } label: {
                    Label(loc("Скачать"), systemImage: "arrow.down.circle")
                }
                .disabled(!controller.canLocalOperate || controller.operationBusy)
            }
            Button {
                path.append(.create(image: reference, name: ""))
            } label: {
                Label(loc("Создать приложение"), systemImage: Glyph.plus.systemName)
            }
            .disabled(!controller.canLocalOperate || controller.operationBusy)
            if installed {
                Button {
                    selectingImages = true
                    selectedImageIDs = installedRowID.map { [$0] } ?? []
                    showInstalled = true
                } label: {
                    Label(loc("Выбрать несколько"), systemImage: "checkmark.circle")
                }
                Button(role: .destructive) {
                    pendingImageDelete = reference
                } label: {
                    Label(loc("Удалить"), systemImage: Glyph.trash.systemName)
                }
                .disabled(!controller.canLocalOperate || controller.operationBusy)
            }
        }
    }

    private func repoMeta(_ repo: CatalogRepository, installed: Bool) -> String {
        var parts: [String] = []
        if installed { parts.append(loc("установлен")) }
        if repo.isOfficial { parts.append("official") }
        if repo.pullCount > 0 { parts.append(pulls(repo.pullCount)) }
        if repo.starCount > 0 { parts.append("★ \(repo.starCount)") }
        return parts.joined(separator: " · ")
    }

    private func pulls(_ count: Int64) -> String {
        if count >= 1_000_000_000 { return String(format: "%.1fB pulls", Double(count) / 1_000_000_000) }
        if count >= 1_000_000 { return String(format: "%.1fM pulls", Double(count) / 1_000_000) }
        if count >= 1_000 { return String(format: "%.1fK pulls", Double(count) / 1_000) }
        return "\(count) pulls"
    }

    private func selectCategory(_ id: String) {
        guard categoryID != id else { return }
        categoryID = id
        Task { await controller.loadCatalog(categoryID: id) }
    }

    // MARK: Каталог Docker Hub
}

/// Подробнее об образе: размер, отпечаток, создание приложения и удаление
/// (макет `s-image`). Платформа всегда одна (arm64), поэтому не показывается.
/// Никакого «Сохранить образ в файл» нет.
struct ImageDetailScreen: View {
    @EnvironmentObject private var controller: EngineController
    let reference: String
    @Binding var path: [AppRoute]
    @State private var hubBrowser: BrowserTarget?

    private var catalogRepo: CatalogRepository {
        var name = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        if let at = name.firstIndex(of: "@") {
            name = String(name[..<at])
        }
        if let colon = name.lastIndex(of: ":"),
           colon > (name.lastIndex(of: "/") ?? name.startIndex) {
            name = String(name[..<colon])
        }
        let parts = name.split(separator: "/").map(String.init)
        let repoName = parts.last ?? name
        let namespace = parts.dropLast().joined(separator: "/")
        let official = namespace.isEmpty || namespace == "library"
        return CatalogRepository(
            name: repoName,
            namespace: official ? "" : namespace,
            isOfficial: official
        )
    }

    var body: some View {
        ScrollView {
            ImageInfoCardContent(
                repo: catalogRepo,
                initialReference: reference,
                showsActions: true,
                initialInstalled: true,
                onCreate: { target in
                    path.append(.create(image: target, name: ""))
                },
                onDeleted: {
                    if !path.isEmpty { path.removeLast() }
                },
                onOpenHub: { url in hubBrowser = BrowserTarget(url: url) }
            )
            .padding(.horizontal, SteadMetrics.screenPadding)
            .padding(.top, 12)
            .padding(.bottom, 128)
        }
        .scrollIndicators(.hidden)
        .steadScreenBackground()
        .navigationTitle("Образ")
        .navigationBarTitleDisplayMode(.inline)
        .steadSolidNavBar()
        .steadChevronBack()
        .task {
            guard controller.imageInspectDetails[reference] == nil, controller.canOperate else { return }
            await controller.inspectImage(reference)
        }
        .fullScreenCover(item: $hubBrowser) { target in
            InAppBrowserSheet(target: target)
        }
    }
}


// MARK: - Карточка образа во весь экран (описание из каталога Docker Hub)

struct CatalogImageSheet: View {
    let repo: CatalogRepository
    let installed: Bool
    let onCreate: (String) -> Void
    let onOpenHub: (URL) -> Void
    /// Полное имя образа для карточки контейнера (например `nginx:latest`);
    /// если не задано — `repo.reference` из каталога.
    var titleReference: String? = nil
    var allowsCreate: Bool = true

    @Environment(\.dismiss) private var dismiss

    private var initialReference: String {
        titleReference ?? repo.reference
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                ImageInfoCardContent(
                    repo: repo,
                    initialReference: initialReference,
                    showsActions: allowsCreate,
                    initialInstalled: installed,
                    onCreate: onCreate,
                    onOpenHub: onOpenHub
                )
                .padding(.horizontal, SteadMetrics.screenPadding)
                .padding(.top, 12)
                .padding(.bottom, 28)
            }
            .scrollIndicators(.hidden)
            .background(SteadColors.bg.ignoresSafeArea())
            .navigationTitle("Образ")
            .navigationBarTitleDisplayMode(.inline)
            .steadSolidNavBar()
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Закрыть") { dismiss() }
                }
            }
        }
    }
}
