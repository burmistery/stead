import SwiftUI
import SteadCore
import DockerAPIKit

// Карточка образа (лист из Библиотеки и экран из «Хранилища»):
// имя → выпадающий список тегов → «Создать приложение»/«Удалить» →
// «О образе» (по выбранному тегу) → «Описание» (markdown).

struct ImageInfoCardContent: View {
    @EnvironmentObject private var controller: EngineController
    let repo: CatalogRepository
    /// Ссылка, по которой открыли карточку (может содержать тег).
    let initialReference: String
    /// Показывать ли пару кнопок «Создать приложение»/«Удалить».
    let showsActions: Bool
    /// Запасной бейдж «Установлен», если `imageRows` ещё не загрузились.
    let initialInstalled: Bool
    let onCreate: (String) -> Void
    var onDeleted: (() -> Void)? = nil
    let onOpenHub: (URL) -> Void

    @State private var selectedTag: String?
    /// Поле тега в карточке: можно выбрать тег из списка или ввести любой
    /// свой, даже отсутствующий в Docker Hub — создание не блокируется.
    @State private var tagInput: String = ""
    @State private var tagEdited = false
    @FocusState private var tagFocused: Bool
    @State private var confirmDelete = false
    @State private var deleting = false
    @State private var actionError: String?

    init(
        repo: CatalogRepository,
        initialReference: String,
        showsActions: Bool,
        initialInstalled: Bool,
        onCreate: @escaping (String) -> Void,
        onDeleted: (() -> Void)? = nil,
        onOpenHub: @escaping (URL) -> Void
    ) {
        self.repo = repo
        self.initialReference = initialReference
        self.showsActions = showsActions
        self.initialInstalled = initialInstalled
        self.onCreate = onCreate
        self.onDeleted = onDeleted
        self.onOpenHub = onOpenHub
        let explicit = Self.tag(from: initialReference)
        _tagInput = State(initialValue: explicit ?? "")
        _tagEdited = State(initialValue: explicit != nil)
    }

    private var unknown: String { loc("неизвестно") }

    /// Теги, уже пришедшие с Docker Hub (для выбранного или исходного образа).
    /// Служебные теги-артефакты (`sha256-*.sig`, `*.sbom`) в список не идут.
    private var loadedTagNames: [String] {
        let raw: [String]
        if let names = initialInfo?.tags.map(\.name), !names.isEmpty { raw = names }
        else if let names = controller.catalogImageInfo[repo.reference]?.tags.map(\.name), !names.isEmpty { raw = names }
        else if let names = controller.catalogImageInfo[initialReference]?.tags.map(\.name), !names.isEmpty { raw = names }
        else {
            let prefix = repo.reference + ":"
            raw = controller.catalogImageInfo.first { entry in
                entry.key.hasPrefix(prefix) && !entry.value.tags.isEmpty
            }?.value.tags.map(\.name) ?? []
        }
        return raw.filter { !Self.isArtifactTag($0) }
    }

    private static func isArtifactTag(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.hasSuffix(".sig")
            || lower.hasSuffix(".sbom")
            || lower.hasSuffix(".att")
            || lower.hasPrefix("sha256-")
    }

    /// Тег по умолчанию, если пользователь не ввёл свой: первый тег в
    /// загруженном списке, пока список не пришёл — latest.
    private func defaultTag(from names: [String]) -> String? {
        names.first
    }

    /// Автозаполнение поля первым загруженным тегом, пока пользователь сам
    /// ничего не ввёл. После автозаполнения поле остаётся полностью
    /// редактируемым: любой введённый текст не перетирается.
    private func fillTagFromOptionsIfNeeded() {
        guard !tagEdited, let first = options.first else { return }
        tagInput = first
        selectedTag = first
        tagEdited = true
    }

    /// Выбранный тег: поле можно редактировать и вводить любой тег, даже
    /// несуществующий, — кнопка «Создать приложение» не блокируется.
    private var resolvedTag: String? {
        let typed = tagInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty { return typed }
        if let explicit = Self.tag(from: initialReference), !explicit.isEmpty { return explicit }
        return defaultTag(from: loadedTagNames)
    }
    private var effectiveTag: String { resolvedTag ?? "latest" }
    private var selectedReference: String {
        if let tag = resolvedTag, !tag.isEmpty { return "\(repo.reference):\(tag)" }
        return initialReference
    }

    private var initialInfo: CatalogImageInfo? {
        controller.catalogImageInfo[initialReference] ?? controller.catalogImageInfo[repo.reference]
    }

    private var selectedInfo: CatalogImageInfo? {
        controller.catalogImageInfo[selectedReference]
    }

    private var tagsInfo: CatalogImageInfo? { initialInfo ?? selectedInfo }

    private var tagLoading: Bool {
        controller.catalogImageInfoLoading.contains(selectedReference)
            || (initialInfo == nil && controller.catalogImageInfoLoading.contains(initialReference))
    }

    private var options: [String] {
        loadedTagNames
    }

    private var currentTag: CatalogImageTag? {
        let list = tagsInfo?.tags ?? selectedInfo?.tags ?? []
        return list.first { resolvedTag != nil && $0.name == resolvedTag }
    }

    private var infoForText: CatalogImageInfo? { initialInfo ?? selectedInfo }

    private var descriptionText: String {
        if let full = infoForText?.fullDescription.trimmingCharacters(in: .whitespacesAndNewlines),
           !full.isEmpty {
            return full
        }
        if let short = infoForText?.description.trimmingCharacters(in: .whitespacesAndNewlines),
           !short.isEmpty {
            return short
        }
        let short = repo.shortDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        return short.isEmpty ? "" : short
    }

    private var digestText: String {
        if let digest = selectedInfo?.digest?.trimmingCharacters(in: .whitespacesAndNewlines),
           !digest.isEmpty {
            return digest
        }
        if let digest = currentTag?.digest?.trimmingCharacters(in: .whitespacesAndNewlines),
           !digest.isEmpty {
            return digest
        }
        if selectedTag == nil,
           let digest = initialInfo?.digest?.trimmingCharacters(in: .whitespacesAndNewlines),
           !digest.isEmpty {
            return digest
        }
        return unknown
    }

    private var sizeText: String {
        if let size = selectedInfo?.sizeBytes, size > 0 { return SteadFormat.bytes(size) }
        if let size = currentTag?.sizeBytes, size > 0 { return SteadFormat.bytes(size) }
        if selectedTag == nil, let size = initialInfo?.sizeBytes, size > 0 {
            return SteadFormat.bytes(size)
        }
        return unknown
    }

    private var updatedText: String {
        let date = selectedInfo?.lastUpdated
            ?? currentTag?.lastUpdated
            ?? (selectedTag == nil ? initialInfo?.lastUpdated : nil)
        guard let date else { return unknown }
        return Self.dateFormatter.string(from: date)
    }

    private var installedRow: ImageRow? {
        if let row = controller.imageRows.first(where: { ImageNameMatch.same($0.reference, selectedReference) }) {
            return row
        }
        if selectedTag == nil {
            return controller.imageRows.first { ImageNameMatch.same($0.reference, repo.reference) }
        }
        return nil
    }

    private var isInstalled: Bool {
        installedRow != nil || (initialInstalled && selectedTag == nil)
    }

    private var inspect: DockerImageInspect? {
        controller.imageInspectDetails[selectedReference]
    }

    private var hubURL: URL? {
        let full = repo.fullName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let name = repo.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !full.isEmpty, !name.isEmpty else { return nil }
        // Docker Hardened Images живут не в /r/, а в каталоге
        // /hardened-images/catalog/dhi/<name>; /r/dhi/<name> отдаёт 404.
        if full.hasPrefix("dhi/") || repo.namespace.lowercased() == "dhi" {
            let hardenedName = full.hasPrefix("dhi/") ? String(full.dropFirst(4)) : name
            return URL(string: "https://hub.docker.com/hardened-images/catalog/dhi/\(hardenedName)")
        }
        if repo.isOfficial && !repo.name.contains("/") {
            return URL(string: "https://hub.docker.com/_/\(name)")
        }
        return URL(string: "https://hub.docker.com/r/\(full)")
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "dd.MM.yyyy"
        return formatter
    }()

    private static func tag(from reference: String) -> String? {
        var clean = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        if let at = clean.firstIndex(of: "@") { clean = String(clean[..<at]) }
        guard let slash = clean.lastIndex(of: "/") else {
            return clean.contains(":") ? String(clean[clean.index(after: clean.lastIndex(of: ":")!)...]) : nil
        }
        let tail = clean[clean.index(after: slash)...]
        guard let colon = tail.lastIndex(of: ":") else { return nil }
        let value = String(tail[tail.index(after: colon)...])
        return value.isEmpty ? nil : value
    }

    private func pulls(_ count: Int64) -> String {
        if count >= 1_000_000_000 { return String(format: "%.1f млрд", Double(count) / 1_000_000_000) }
        if count >= 1_000_000 { return String(format: "%.1f млн", Double(count) / 1_000_000) }
        if count >= 1_000 { return String(format: "%.1f тыс.", Double(count) / 1_000) }
        return "\(count)"
    }

    private func shortDigest(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let body = trimmed.hasPrefix("sha256:") ? String(trimmed.dropFirst(7)) : trimmed
        return "sha256:\(body.prefix(12))…"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            PlainSectionLabel(text: "Тег")
            tagPicker
            if showsActions {
                actionButtons
            }
            PlainSectionLabel(text: "О образе")
            aboutCard
            if let hubURL {
                Button {
                    onOpenHub(hubURL)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: Glyph.arrowNE.systemName)
                            .font(.system(size: 13, weight: .semibold))
                        Text("Открыть в Docker Hub")
                            .font(.system(size: 15, weight: .semibold))
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(SecondaryButtonStyle())
                .padding(.top, 14)
            }
            PlainSectionLabel(text: "Описание")
            descriptionCard
        }
        .task(id: selectedReference) {
            fillTagFromOptionsIfNeeded()
            await controller.fetchCatalogImageInfo(reference: selectedReference)
            fillTagFromOptionsIfNeeded()
        }
        .onChange(of: loadedTagNames) { _, _ in
            fillTagFromOptionsIfNeeded()
        }
        .confirmationDialog("Удалить образ?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Удалить", role: .destructive) { deleteInstalled() }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Приложения, созданные из образа, останутся. Образ можно скачать заново.")
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            GlyphTile(
                glyph: AppCatalog.glyph(for: repo.reference),
                tint: AppCatalog.tint(for: repo.reference),
                size: .lg,
                image: repo.reference
            )
            VStack(alignment: .leading, spacing: 5) {
                Text(AppCatalog.nativeName(for: repo.reference))
                    .font(.system(size: 19, weight: .bold))
                    .foregroundStyle(SteadColors.label)
                    .lineLimit(2)
                    .minimumScaleFactor(0.75)
                Text("\(repo.reference):\(effectiveTag)")
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(SteadColors.label3)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    if repo.isOfficial { tag("Официальный") }
                    if repo.isAutomated { tag("Проверенный издатель") }
                    if isInstalled { tag("Установлен") }
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .steadCard()
    }

    private var tagPicker: some View {
        HStack(spacing: 8) {
            Text("Тег")
                .font(SteadFont.sub)
                .foregroundStyle(SteadColors.label2)
            Spacer(minLength: 8)
            HStack(spacing: 3) {
                TextField(
                    "",
                    text: Binding(
                        get: { tagInput },
                        set: { value in
                            tagInput = value
                            tagEdited = true
                            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                            selectedTag = trimmed.isEmpty ? nil : trimmed
                        }
                    ),
                    prompt: Text(effectiveTag).foregroundStyle(SteadColors.label3)
                )
                .font(.system(size: 13, weight: .medium, design: .monospaced))
                .foregroundStyle(SteadColors.label)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .focused($tagFocused)
                .onSubmit { tagFocused = false }
                .frame(minWidth: 0)
                .padding(.horizontal, 10)
                .frame(height: 34)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.white.opacity(0.08))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(SteadColors.blue, lineWidth: tagFocused ? 1.5 : 0)
                )
                if tagLoading {
                    ProgressView().controlSize(.small)
                }
                Menu {
                    if tagLoading {
                        Button(loc("Загружаю теги…")) {}
                            .disabled(true)
                    } else if options.isEmpty {
                        Button(loc("Повторить")) {
                            Task {
                                await controller.fetchCatalogImageInfo(
                                    reference: selectedReference,
                                    refresh: true
                                )
                                fillTagFromOptionsIfNeeded()
                            }
                        }
                    } else {
                        ForEach(options, id: \.self) { name in
                            Button {
                                tagInput = name
                                selectedTag = name
                                tagEdited = true
                            } label: {
                                if name == effectiveTag {
                                    Label(name, systemImage: "checkmark")
                                } else {
                                    Text(name)
                                }
                            }
                        }
                    }
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(SteadColors.blue)
                        .frame(width: 26, height: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(loc("Выбрать тег из списка"))
            }
            .frame(maxWidth: 215)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(minHeight: 46)
        .steadCard()
    }

    private var actionButtons: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Button {
                    beginCreate()
                } label: {
                    Text("Создать приложение")
                }
                .buttonStyle(PrimaryButtonStyle(tint: SteadColors.blue))
                .disabled(!controller.canLocalOperate || deleting)
                if installedRow != nil {
                    Button {
                        confirmDelete = true
                    } label: {
                        Text(deleting ? loc("Удаляю…") : loc("Удалить"))
                    }
                    .buttonStyle(ImageDangerButtonStyle())
                    .disabled(deleting || !controller.canLocalOperate || controller.operationBusy)
                }
            }
            if let actionError, !actionError.isEmpty {
                Text(loc(actionError))
                    .font(SteadFont.caption)
                    .foregroundStyle(SteadColors.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.top, 14)
    }

    private var aboutCard: some View {
        VStack(spacing: 0) {
            KeyValueRow(key: "Размер", value: sizeText)
            ListDivider()
            if let inspect, !inspect.diffIDs.isEmpty {
                KeyValueRow(key: "Слоёв", value: "\(inspect.diffIDs.count)")
                ListDivider()
            }
            KeyValueRow(key: "Digest", value: digestText, mono: true)
            ListDivider()
            KeyValueRow(
                key: "Издатель",
                value: repo.isOfficial ? "Официальный" : (repo.namespace.isEmpty ? unknown : repo.namespace)
            )
            ListDivider()
            let pullsCount = infoForText?.pullCount ?? repo.pullCount
            KeyValueRow(key: "Загрузок", value: pullsCount > 0 ? pulls(pullsCount) : unknown)
            ListDivider()
            let stars = infoForText?.starCount ?? repo.starCount
            KeyValueRow(key: "Звёзд", value: stars > 0 ? "\(stars)" : unknown)
            ListDivider()
            KeyValueRow(key: "Обновлён", value: updatedText)
        }
        .steadCard()
    }

    private var descriptionCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            if tagLoading && infoForText == nil {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(loc("Загружаю описание…"))
                        .font(SteadFont.sub)
                        .foregroundStyle(SteadColors.label2)
                }
            } else if descriptionText.isEmpty {
                Text(unknown)
                    .font(SteadFont.body)
                    .foregroundStyle(SteadColors.label)
            } else {
                MarkdownDocumentView(descriptionText)
            }
            if let error = controller.catalogImageInfoErrors[selectedReference],
               !error.isEmpty, infoForText == nil {
                Text(loc(error))
                    .font(SteadFont.caption)
                    .foregroundStyle(SteadColors.label2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .steadCard()
    }

    /// Создание с любым тегом (даже несуществующим): не проверяем наличие
    /// тега по Docker Hub и не блокируем кнопку, если список тегов не пришёл.
    private func beginCreate() {
        actionError = nil
        let tag = resolvedTag?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let finalTag = tag.isEmpty ? "latest" : tag
        onCreate("\(repo.reference):\(finalTag)")
    }

    private func deleteInstalled() {
        guard let row = installedRow else { return }
        deleting = true
        actionError = nil
        Task { @MainActor in
            let error = await controller.removeImage(reference: row.reference)
            deleting = false
            if let error, !error.isEmpty {
                actionError = error
            } else {
                onDeleted?()
            }
        }
    }

    private func tag(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(SteadColors.label2)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color.primary.opacity(0.08), in: Capsule())
    }
}

struct ImageDangerButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(SteadColors.red)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 13)
            .background(
                SteadColors.red.opacity(configuration.isPressed ? 0.22 : 0.14),
                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
            )
    }
}
