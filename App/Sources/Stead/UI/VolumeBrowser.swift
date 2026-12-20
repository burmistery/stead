import SwiftUI
import UniformTypeIdentifiers
import UIKit
import SteadCore
import DockerAPIKit

// Тома (`s-volumes`) и файловый менеджер тома (`s-volfiles`) по §1.51:
// квадратная сетка, выделение, копирование/перемещение, перетаскивание.

private func volumeErrorText(_ error: Error) -> String {
    (error as? DockerClientError)?.description ?? error.localizedDescription
}

@MainActor
private func volumeDisplayName(_ controller: EngineController, dockerName: String) -> String {
    if let volume = controller.volumes.first(where: { $0.name == dockerName }) {
        return volumeDisplayName(volume)
    }
    return dockerName
}

private func volumeDisplayName(_ volume: DockerVolume) -> String {
    if let label = volume.labels["stead.name"], !label.isEmpty { return label }
    return volume.name
}

/// Отображаемое имя тома для других экранов (пока без хелпера движка).
func volumeDisplayTitle(_ volume: DockerVolume) -> String {
    volumeDisplayName(volume)
}

@MainActor
func volumeDisplayTitle(forDockerName name: String, controller: EngineController) -> String {
    volumeDisplayName(controller, dockerName: name)
}

private func joinVolumePath(_ name: String, in directory: String) -> String {
    directory == "/" ? "/\(name)" : "\(directory)/\(name)"
}

private func parentVolumePath(_ path: String) -> String {
    let parts = path.split(separator: "/").map(String.init)
    if parts.count <= 1 { return "/" }
    return "/" + parts.dropLast().joined(separator: "/")
}

private func normalizeVolumePath(_ path: String) -> String {
    let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed != "/" else { return "/" }
    let parts = trimmed.split(separator: "/").map(String.init)
    return "/" + parts.joined(separator: "/")
}

private func uniqueVolumeEntryName(_ raw: String, in existingLowercased: Set<String>) -> String {
    if !existingLowercased.contains(raw.lowercased()) { return raw }
    let ns = raw as NSString
    let ext = ns.pathExtension
    let base = ns.deletingPathExtension
    var index = 2
    while true {
        let candidate: String
        if !ext.isEmpty, !raw.hasPrefix(".") {
            candidate = "\(base) \(index).\(ext)"
        } else {
            candidate = "\(raw) \(index)"
        }
        if !existingLowercased.contains(candidate.lowercased()) { return candidate }
        index += 1
    }
}

// MARK: - Экран «Тома»

struct VolumesScreen: View {
    @EnvironmentObject private var controller: EngineController
    @Binding var path: [AppRoute]
    var rootTitle: String = "Тома"
    var showDeviceFree: Bool = false

    @State private var showCreate = false
    @State private var actionError: String?
    @State private var pendingDelete: DockerVolume?

    private let columns = [
        GridItem(.adaptive(minimum: 70, maximum: 86), spacing: 12, alignment: .top)
    ]

    private var volumes: [DockerVolume] {
        controller.volumes.sorted { lhs, rhs in
            volumeDisplayName(lhs).localizedCaseInsensitiveCompare(volumeDisplayName(rhs)) == .orderedAscending
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if showDeviceFree {
                    Text(deviceFreeCaption)
                        .font(SteadFont.caption)
                        .foregroundStyle(SteadColors.label2)
                        .padding(.top, 4)
                }

                if controller.volumesLoading && volumes.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(loc("Читаю тома…"))
                            .font(SteadFont.caption)
                            .foregroundStyle(SteadColors.label2)
                        Spacer(minLength: 0)
                    }
                    .padding(.top, 20)
                } else if let error = controller.volumesError, volumes.isEmpty {
                    InfoNote(text: error)
                        .padding(.top, 12)
                } else if volumes.isEmpty {
                    VStack(alignment: .leading, spacing: 14) {
                        InfoNote(text: loc("Томов пока нет. Том появится, когда приложение подключит папку для данных."))
                        Button {
                            showCreate = true
                        } label: {
                            Label(loc("Новый том"), systemImage: "plus")
                        }
                        .buttonStyle(PrimaryButtonStyle())
                        .disabled(!controller.canLocalOperate)
                    }
                    .padding(.top, 12)
                } else {
                    LazyVGrid(columns: columns, spacing: 18) {
                        ForEach(volumes, id: \.name) { volume in
                            volumeTile(volume)
                        }
                    }
                    .padding(.top, 14)
                }

                if let actionError, !actionError.isEmpty {
                    errorBanner(actionError) { self.actionError = nil }
                        .padding(.top, 12)
                }
            }
            .padding(.horizontal, SteadMetrics.screenPadding)
            .padding(.bottom, 128)
        }
        .scrollIndicators(.hidden)
        .steadScreenBackground()
        .navigationTitle(loc(rootTitle))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    showCreate = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 17, weight: .semibold))
                }
                .accessibilityLabel(loc("Новый том"))
                .disabled(!controller.canLocalOperate)
            }
        }
        .task { await controller.loadVolumes() }
        .refreshable { await controller.loadVolumes() }
        .sheet(isPresented: $showCreate) {
            VolumeNameSheet(
                title: loc("Новый том"),
                placeholder: loc("Имя тома"),
                confirmTitle: loc("Создать"),
                initialName: ""
            ) { name in
                await controller.createVolume(name: name)
            }
        }
        .confirmationDialog(
            loc("Удалить том «%@»?", pendingDelete.map(volumeDisplayName) ?? ""),
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible
        ) {
            Button(loc("Удалить"), role: .destructive) { deletePending() }
            Button(loc("Отмена"), role: .cancel) { pendingDelete = nil }
        } message: {
            Text(loc("Данные в томе будут потеряны. Если том использует запущенное приложение, удаление не пройдёт."))
        }
    }

    @ViewBuilder
    private func volumeTile(_ volume: DockerVolume) -> some View {
        let title = volumeDisplayName(volume)
        VStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(GlyphTint.orange.gradient)
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    Image(systemName: Glyph.db.systemName)
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.5)
                }
                .shadow(color: .black.opacity(0.28), radius: 8, x: 0, y: 6)
            Text(verbatim: title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(SteadColors.label)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
            Text(verbatim: volumeSubtitle(volume))
                .font(.system(size: 10.5))
                .foregroundStyle(SteadColors.label2)
                .lineLimit(1)
                .frame(maxWidth: .infinity)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            path.append(.volumeFiles(volume: volume.name, path: "/"))
        }
        .contextMenu {
            Button {
                path.append(.volumeFiles(volume: volume.name, path: "/"))
            } label: {
                Label(loc("Открыть"), systemImage: Glyph.folder.systemName)
            }
            Button(role: .destructive) {
                pendingDelete = volume
            } label: {
                Label(loc("Удалить том"), systemImage: Glyph.trash.systemName)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }

    private func volumeSubtitle(_ volume: DockerVolume) -> String {
        var parts: [String] = []
        if volume.sizeBytes > 0 { parts.append(SteadFormat.bytes(volume.sizeBytes)) }
        if volume.refCount > 0 {
            parts.append(loc("используется: %lld", volume.refCount))
        } else {
            parts.append(loc("не используется"))
        }
        return parts.joined(separator: " · ")
    }

    private var deviceFreeCaption: String {
        guard let values = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let capacity = values.volumeAvailableCapacityForImportantUsage, capacity > 0 else {
            return loc("Тома данных ваших приложений")
        }
        return loc("Свободно на iPhone: %@", SteadFormat.bytes(capacity))
    }

    private func deletePending() {
        guard let volume = pendingDelete else { return }
        pendingDelete = nil
        Task {
            actionError = nil
            if let error = await controller.deleteVolume(name: volume.name), !error.isEmpty {
                actionError = error
            }
        }
    }

    private func errorBanner(_ text: String, dismiss: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(loc(text))
                .font(SteadFont.caption)
                .foregroundStyle(SteadColors.red)
                .textSelection(.enabled)
            Spacer(minLength: 0)
            Button(loc("Скрыть")) { dismiss() }
                .font(SteadFont.caption)
        }
        .padding(12)
        .steadCard()
    }
}

// MARK: - Файлы тома

struct VolumeFilesScreen: View {
    @EnvironmentObject private var controller: EngineController
    let volume: String
    @Binding var pathStack: [AppRoute]

    @State private var currentPath: String
    @State private var listing: DockerVolumeListing?
    @State private var loading = true
    @State private var loadError: String?
    @State private var actionError: String?
    @State private var toast: String?

    // Выделение
    @State private var selectionMode = false
    @State private var selectedPaths: Set<String> = []

    // Диалоги имени
    @State private var prompt: FilePrompt?
    @State private var showImporter = false
    @State private var isImporting = false

    // Удаление
    @State private var pendingDeletePaths: [DockerVolumeFileEntry] = []
    @State private var confirmDelete = false

    // Копирование / перемещение
    @State private var pendingTransfer: PendingTransfer?
    @State private var isTransferring = false

    // Перетаскивание
    @State private var dropTargetPath: String?
    @State private var gridDropTargeted = false
    private let dragPrefix = "stead-volpath:"

    // Экспорт
    @State private var exportedFile: ExportedVolumeFile?
    @State private var showExportSheet = false

    private let columns = [
        GridItem(.adaptive(minimum: 66, maximum: 80), spacing: 10, alignment: .top)
    ]

    init(volume: String, path: String, pathStack: Binding<[AppRoute]>) {
        self.volume = volume
        self._pathStack = pathStack
        self._currentPath = State(initialValue: normalizeVolumePath(path))
    }

    private enum FilePrompt: Identifiable {
        case newFolder
        case newFile
        case rename(DockerVolumeFileEntry)

        var id: String {
            switch self {
            case .newFolder: return "new-folder"
            case .newFile: return "new-file"
            case .rename(let entry): return "rename-\(entry.path)"
            }
        }
    }

    private struct PendingTransfer {
        let paths: [String]
        let move: Bool
    }

    private struct ExportedVolumeFile: Identifiable {
        let url: URL
        var id: String { url.path }
    }

    private var displayVolume: String { volumeDisplayName(controller, dockerName: volume) }

    private var entries: [DockerVolumeFileEntry] {
        (listing?.entries ?? []).sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    private var crumb: String {
        let parts = currentPath.split(separator: "/").map(String.init)
        return ([displayVolume] + parts).joined(separator: " / ")
    }

    private var currentFolderTitle: String {
        if let last = currentPath.split(separator: "/").last { return String(last) }
        return displayVolume
    }

    private var allSelected: Bool {
        !entries.isEmpty && entries.allSatisfy { selectedPaths.contains($0.path) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                pathHeader

                if let actionError, !actionError.isEmpty {
                    errorBanner(actionError) { self.actionError = nil }
                        .padding(.top, 10)
                }
                if isImporting || isTransferring {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(loc(isImporting ? "Импортирую файлы…" : "Перемещаю…"))
                            .font(SteadFont.caption)
                            .foregroundStyle(SteadColors.label2)
                        Spacer(minLength: 0)
                    }
                    .padding(.top, 10)
                }

                content
            }
            .padding(.horizontal, SteadMetrics.screenPadding)
            .padding(.bottom, 150)
        }
        .scrollIndicators(.hidden)
        .steadScreenBackground()
        .contentShape(Rectangle())
        .dropDestination(for: String.self) { items, _ in
            guard let payload = items.first, let source = decodeDrag(payload) else { return false }
            Task { await moveDropped(source, toDirectory: currentPath) }
            return true
        } isTargeted: { targeted in
            gridDropTargeted = targeted
        }
        .navigationTitle(currentFolderTitle)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar { toolbarContent }
        .task(id: currentPath) { await reload() }
        .refreshable { await reload() }
        .sheet(item: $prompt) { prompt in
            promptSheet(prompt)
        }
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true,
            onCompletion: handleImport
        )
        .sheet(isPresented: $showExportSheet, onDismiss: {
            if let exportedFile { try? FileManager.default.removeItem(at: exportedFile.url) }
            self.exportedFile = nil
        }) {
            if let exportedFile {
                VolumeExportSheet(url: exportedFile.url)
            }
        }
        .confirmationDialog(
            deleteDialogTitle,
            isPresented: $confirmDelete,
            titleVisibility: .visible
        ) {
            Button(loc("Удалить"), role: .destructive) { deletePendingEntries() }
            Button(loc("Отмена"), role: .cancel) { pendingDeletePaths = [] }
        } message: {
            Text(deleteDialogMessage)
        }
        .overlay(alignment: .bottom) {
            bottomBars
        }
        .overlay(alignment: .bottom) {
            if let toast {
                ToastView(text: toast)
                    .padding(.bottom, pendingTransfer != nil || selectionMode ? 152 : 104)
                    .transition(.opacity)
            }
        }
    }

    private var pathHeader: some View {
        HStack(spacing: 6) {
            Image(systemName: Glyph.folder.systemName)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(SteadColors.orange)
            Text(verbatim: crumb)
                .font(SteadFont.monoSmall)
                .foregroundStyle(SteadColors.label2)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
            Spacer(minLength: 0)
            if gridDropTargeted {
                Text(loc("Переместить сюда"))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(SteadColors.blue)
            }
        }
        .padding(.horizontal, 4)
        .padding(.top, 6)
        .padding(.bottom, 12)
    }

    @ViewBuilder
    private var content: some View {
        if loading && listing == nil {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(loc("Читаю папку…"))
                    .font(SteadFont.caption)
                    .foregroundStyle(SteadColors.label2)
                Spacer(minLength: 0)
            }
            .padding(.top, 20)
        } else if let loadError {
            InfoNote(text: loadError).padding(.top, 12)
        } else if entries.isEmpty {
            InfoNote(text: loc("Папка пуста")).padding(.top, 12)
        } else {
            LazyVGrid(columns: columns, spacing: 16) {
                ForEach(entries) { entry in
                    fileTile(entry)
                }
            }
            .padding(.top, 2)
        }
    }

    @ViewBuilder
    private func fileTile(_ entry: DockerVolumeFileEntry) -> some View {
        let selected = selectedPaths.contains(entry.path)
        if selectionMode {
            tileBody(entry, selected: selected)
                .contentShape(Rectangle())
                .onTapGesture {
                    if selected { selectedPaths.remove(entry.path) } else { selectedPaths.insert(entry.path) }
                    Haptics.tap()
                }
        } else {
            tileBody(entry, selected: false)
                .contentShape(Rectangle())
                .onTapGesture {
                    open(entry)
                }
                .contextMenu {
                    fileMenu(entry)
                }
                .draggable(dragPrefix + entry.path)
                .dropDestination(for: String.self) { items, _ in
                    guard entry.isDirectory, let payload = items.first, let source = decodeDrag(payload) else {
                        return false
                    }
                    Task { await moveDropped(source, toDirectory: entry.path) }
                    return true
                } isTargeted: { targeted in
                    if targeted {
                        dropTargetPath = entry.path
                    } else if dropTargetPath == entry.path {
                        dropTargetPath = nil
                    }
                }
        }
    }

    @ViewBuilder
    private func tileBody(_ entry: DockerVolumeFileEntry, selected: Bool) -> some View {
        let tint: GlyphTint = entry.isDirectory ? .blue : .teal
        let isDropTarget = dropTargetPath == entry.path
        VStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(tint.gradient)
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    Image(systemName: entry.isDirectory ? Glyph.folder.systemName : Glyph.doc.systemName)
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(isDropTarget ? SteadColors.blue : Color.white.opacity(0.22),
                                      lineWidth: isDropTarget ? 2.5 : 0.5)
                }
                .overlay(alignment: .topTrailing) {
                    if selectionMode {
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 22, weight: .semibold))
                            .foregroundStyle(selected ? SteadColors.blue : Color.white.opacity(0.95))
                            .background(Circle().fill(Color.black.opacity(0.35)).padding(2))
                            .padding(5)
                    }
                }
                .shadow(color: .black.opacity(0.28), radius: 8, x: 0, y: 6)
                .scaleEffect(isDropTarget && gridDropTargeted ? 1.04 : 1)
                .animation(.easeOut(duration: 0.12), value: isDropTarget)
            Text(verbatim: entry.name)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(SteadColors.label)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
            if let subtitle = entrySubtitle(entry) {
                Text(verbatim: subtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(SteadColors.label2)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity)
            }
        }
    }

    @ViewBuilder
    private func fileMenu(_ entry: DockerVolumeFileEntry) -> some View {
        if entry.isDirectory {
            Button { open(entry) } label: { Label(loc("Открыть"), systemImage: Glyph.folder.systemName) }
        } else {
            Button { open(entry) } label: { Label(loc("Открыть"), systemImage: Glyph.doc.systemName) }
        }
        Button {
            beginTransfer(paths: [entry.path], move: false)
        } label: {
            Label(loc("Копировать"), systemImage: "doc.on.doc")
        }
        Button {
            beginTransfer(paths: [entry.path], move: true)
        } label: {
            Label(loc("Переместить"), systemImage: "arrow.right.doc.on.clipboard")
        }
        Button {
            prompt = .rename(entry)
        } label: {
            Label(loc("Переименовать"), systemImage: Glyph.pencil.systemName)
        }
        if !entry.isDirectory {
            Button {
                Task { await exportFile(entry) }
            } label: {
                Label(loc("Экспорт"), systemImage: Glyph.share.systemName)
            }
        }
        Divider()
        Button(role: .destructive) {
            pendingDeletePaths = [entry]
            confirmDelete = true
        } label: {
            Label(loc("Удалить"), systemImage: Glyph.trash.systemName)
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .navigationBarLeading) {
            if selectionMode {
                Button(loc("Отмена")) { endSelection() }
            } else {
                Button {
                    goBack()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 17, weight: .semibold))
                }
                .accessibilityLabel(loc("Назад"))
            }
        }
        ToolbarItem(placement: .navigationBarTrailing) {
            if selectionMode {
                Button(allSelected ? loc("Снять выбор") : loc("Выделить все")) {
                    if allSelected { selectedPaths = [] } else { selectedPaths = Set(entries.map(\.path)) }
                }
                .disabled(entries.isEmpty)
            } else {
                HStack(spacing: 12) {
                    Button(loc("Выбрать")) {
                        selectionMode = true
                        selectedPaths = []
                        pendingTransfer = nil
                        Haptics.tap()
                    }
                    .font(.system(size: 15, weight: .semibold))
                    .disabled(entries.isEmpty || loading || isImporting)

                    Menu {
                        Button {
                            prompt = .newFolder
                        } label: {
                            Label(loc("Новая папка"), systemImage: "folder.badge.plus")
                        }
                        Button {
                            prompt = .newFile
                        } label: {
                            Label(loc("Новый файл"), systemImage: "doc.badge.plus")
                        }
                        Button {
                            showImporter = true
                        } label: {
                            Label(loc("Импорт файла"), systemImage: "square.and.arrow.down")
                        }
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 17, weight: .semibold))
                    }
                    .accessibilityLabel(loc("Добавить"))
                }
            }
        }
    }

    @ViewBuilder
    private var bottomBars: some View {
        if selectionMode {
            HStack(spacing: 8) {
                Text(loc("Выбрано: %lld", selectedPaths.count))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(SteadColors.label)
                Spacer(minLength: 4)
                barButton(loc("Копировать"), disabled: selectedPaths.isEmpty) {
                    beginTransfer(paths: Array(selectedPaths), move: false)
                }
                barButton(loc("Переместить"), disabled: selectedPaths.isEmpty) {
                    beginTransfer(paths: Array(selectedPaths), move: true)
                }
                Button(loc("Удалить")) {
                    let selected = entries.filter { selectedPaths.contains($0.path) }
                    guard !selected.isEmpty else { return }
                    pendingDeletePaths = selected
                    confirmDelete = true
                }
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
                .background(SteadColors.red.opacity(selectedPaths.isEmpty ? 0.45 : 1), in: Capsule())
                .disabled(selectedPaths.isEmpty)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .glassPill(radius: 22)
            .padding(.horizontal, 16)
            .padding(.bottom, 96)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if let pendingTransfer {
            HStack(spacing: 8) {
                Image(systemName: pendingTransfer.move ? "arrow.right.doc.on.clipboard" : "doc.on.doc")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(SteadColors.label2)
                Text(verbatim: transferSummary(pendingTransfer))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(SteadColors.label)
                    .lineLimit(1)
                Spacer(minLength: 4)
                barButton(pendingTransfer.move ? loc("Переместить сюда") : loc("Вставить сюда"),
                          disabled: isTransferring) {
                    Task { await performTransfer() }
                }
                Button(loc("Отмена")) {
                    self.pendingTransfer = nil
                }
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(SteadColors.label2)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .glassPill(radius: 22)
            .padding(.horizontal, 16)
            .padding(.bottom, 96)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private func barButton(_ title: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .background(SteadColors.blue.opacity(disabled ? 0.45 : 1), in: Capsule())
            .disabled(disabled)
    }

    private func transferSummary(_ transfer: PendingTransfer) -> String {
        if transfer.paths.count == 1 {
            let name = (transfer.paths[0] as NSString).lastPathComponent
            return transfer.move ? loc("Переместить «%@»", name) : loc("Копировать «%@»", name)
        }
        let count = transfer.paths.count
        return transfer.move ? loc("Переместить элементов: %lld", count) : loc("Копировать элементов: %lld", count)
    }

    @ViewBuilder
    private func promptSheet(_ prompt: FilePrompt) -> some View {
        switch prompt {
        case .newFolder:
            VolumeNameSheet(
                title: loc("Новая папка"),
                placeholder: loc("Имя папки"),
                confirmTitle: loc("Создать"),
                initialName: ""
            ) { name in
                await createFolder(named: name)
            }
        case .newFile:
            VolumeNameSheet(
                title: loc("Новый файл"),
                placeholder: loc("Имя файла"),
                confirmTitle: loc("Создать"),
                initialName: ""
            ) { name in
                await createTextFile(named: name)
            }
        case .rename(let entry):
            VolumeNameSheet(
                title: loc("Переименовать"),
                placeholder: loc("Новое имя"),
                confirmTitle: loc("Сохранить"),
                initialName: entry.name
            ) { name in
                await rename(entry, to: name)
            }
        }
    }

    private func errorBanner(_ text: String, dismiss: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(loc(text))
                .font(SteadFont.caption)
                .foregroundStyle(SteadColors.red)
                .textSelection(.enabled)
            Spacer(minLength: 0)
            Button(loc("Скрыть")) { dismiss() }
                .font(SteadFont.caption)
        }
        .padding(12)
        .steadCard()
    }

    private func entrySubtitle(_ entry: DockerVolumeFileEntry) -> String? {
        if entry.isDirectory {
            if let link = entry.symlink { return loc("ссылка → %@", link) }
            return nil
        }
        var parts = [SteadFormat.bytes(entry.sizeBytes)]
        if let link = entry.symlink { parts.append(loc("ссылка → %@", link)) }
        return parts.joined(separator: " · ")
    }

    private var deleteDialogTitle: String {
        if pendingDeletePaths.count == 1 {
            let entry = pendingDeletePaths[0]
            return entry.isDirectory
                ? loc("Удалить папку «%@»?", entry.name)
                : loc("Удалить файл «%@»?", entry.name)
        }
        return loc("Удалить выбранное: %lld", pendingDeletePaths.count)
    }

    private var deleteDialogMessage: String {
        let anyFolder = pendingDeletePaths.contains { $0.isDirectory }
        return anyFolder
            ? loc("Папки и все файлы внутри будут удалены без возможности восстановления.")
            : loc("Файлы будут удалены без возможности восстановления.")
    }

    // MARK: Действия

    private func goBack() {
        if currentPath != "/" {
            currentPath = parentVolumePath(currentPath)
            selectedPaths = []
        } else if !pathStack.isEmpty {
            pathStack.removeLast()
        }
    }

    private func open(_ entry: DockerVolumeFileEntry) {
        if entry.isDirectory {
            listing = nil
            currentPath = normalizeVolumePath(entry.path)
        } else {
            pathStack.append(.volumeEdit(volume: volume, path: entry.path))
        }
    }

    private func endSelection() {
        selectionMode = false
        selectedPaths = []
    }

    private func beginTransfer(paths: [String], move: Bool) {
        let unique = Array(Set(paths)).sorted()
        guard !unique.isEmpty else { return }
        pendingTransfer = PendingTransfer(paths: unique, move: move)
        endSelection()
        Haptics.tap()
    }

    private func reload() async {
        loading = true
        loadError = nil
        do {
            let result = try await controller.listVolumeFiles(volume: volume, path: currentPath)
            listing = result
            let existing = Set(result.entries.map(\.path))
            selectedPaths = selectedPaths.intersection(existing)
        } catch {
            listing = nil
            loadError = volumeErrorText(error)
        }
        loading = false
    }

    private func createFolder(named raw: String) async -> String? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return loc("Укажите имя папки") }
        guard !name.contains("/") else { return loc("Имя не может содержать «/»") }
        guard name != ".", name != ".." else { return loc("Такое имя нельзя использовать") }
        if entries.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            return loc("Папка или файл с таким именем уже есть")
        }
        do {
            try await controller.createVolumeDirectory(volume: volume, path: joinVolumePath(name, in: currentPath))
            await reload()
            showToast(loc("Папка создана"))
            return nil
        } catch {
            return volumeErrorText(error)
        }
    }

    private func createTextFile(named raw: String) async -> String? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return loc("Укажите имя файла") }
        guard !name.contains("/") else { return loc("Имя не может содержать «/»") }
        guard name != ".", name != ".." else { return loc("Такое имя нельзя использовать") }
        if entries.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            return loc("Папка или файл с таким именем уже есть")
        }
        let fullPath = joinVolumePath(name, in: currentPath)
        do {
            _ = try await controller.writeVolumeFile(volume: volume, path: fullPath, data: Data())
            await reload()
            pathStack.append(.volumeEdit(volume: volume, path: fullPath))
            return nil
        } catch {
            return volumeErrorText(error)
        }
    }

    private func rename(_ entry: DockerVolumeFileEntry, to raw: String) async -> String? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return loc("Укажите новое имя") }
        guard !name.contains("/") else { return loc("Имя не может содержать «/»") }
        guard name != ".", name != ".." else { return loc("Такое имя нельзя использовать") }
        guard name != entry.name else { return nil }
        if entries.contains(where: { $0.path != entry.path && $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            return loc("Папка или файл с таким именем уже есть")
        }
        let destination = joinVolumePath(name, in: parentVolumePath(entry.path))
        do {
            try await controller.moveOrCopyVolumePath(volume: volume, from: entry.path, to: destination, move: true, overwrite: false)
            await reload()
            showToast(loc("Переименовано"))
            return nil
        } catch {
            return volumeErrorText(error)
        }
    }

    private func deletePendingEntries() {
        let targets = pendingDeletePaths
        pendingDeletePaths = []
        guard !targets.isEmpty else { return }
        Task {
            actionError = nil
            var errors: [String] = []
            for entry in targets {
                do {
                    try await controller.deleteVolumePath(volume: volume, path: entry.path, recursive: entry.isDirectory)
                } catch {
                    errors.append("\(entry.name): \(volumeErrorText(error))")
                }
            }
            await reload()
            endSelection()
            if !errors.isEmpty {
                actionError = errors.joined(separator: "\n")
            } else {
                showToast(loc("Удалено"))
                Haptics.success()
            }
        }
    }

    private func performTransfer() async {
        guard let transfer = pendingTransfer, !isTransferring else { return }
        isTransferring = true
        actionError = nil
        var used = Set(entries.map { $0.name.lowercased() })
        var errors: [String] = []
        for source in transfer.paths {
            let name = (source as NSString).lastPathComponent
            if transfer.move && parentVolumePath(source) == currentPath {
                errors.append(loc("«%@» уже в этой папке", name))
                continue
            }
            if currentPath == source || currentPath.hasPrefix(source + "/") {
                errors.append(loc("Нельзя переместить «%@» внутрь себя", name))
                continue
            }
            let destName = uniqueVolumeEntryName(name, in: used)
            used.insert(destName.lowercased())
            let destination = joinVolumePath(destName, in: currentPath)
            do {
                try await controller.moveOrCopyVolumePath(volume: volume, from: source, to: destination, move: transfer.move, overwrite: false)
            } catch {
                errors.append("\(name): \(volumeErrorText(error))")
            }
        }
        pendingTransfer = nil
        isTransferring = false
        await reload()
        if !errors.isEmpty {
            actionError = errors.joined(separator: "\n")
        } else {
            showToast(transfer.move ? loc("Перемещено") : loc("Скопировано"))
            Haptics.success()
        }
    }

    private func decodeDrag(_ payload: String) -> String? {
        guard payload.hasPrefix(dragPrefix) else { return nil }
        let path = String(payload.dropFirst(dragPrefix.count))
        return path.isEmpty ? nil : path
    }

    private func moveDropped(_ source: String, toDirectory directory: String) async {
        if source == directory || directory.hasPrefix(source + "/") {
            actionError = loc("Нельзя переместить «%@» внутрь себя", (source as NSString).lastPathComponent)
            return
        }
        if parentVolumePath(source) == directory { return }
        do {
            let destListing: DockerVolumeListing?
            if directory == currentPath {
                destListing = listing
            } else {
                destListing = try await controller.listVolumeFiles(volume: volume, path: directory)
            }
            let used = Set((destListing?.entries ?? []).map { $0.name.lowercased() })
            let destName = uniqueVolumeEntryName((source as NSString).lastPathComponent, in: used)
            let destination = joinVolumePath(destName, in: directory)
            try await controller.moveOrCopyVolumePath(volume: volume, from: source, to: destination, move: true, overwrite: false)
            await reload()
            showToast(loc("Перемещено"))
            Haptics.success()
        } catch {
            actionError = volumeErrorText(error)
        }
    }

    private func exportFile(_ entry: DockerVolumeFileEntry) async {
        actionError = nil
        do {
            let data = try await controller.readVolumeFile(volume: volume, path: entry.path)
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("stead-volume-export", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent(entry.name)
            if FileManager.default.fileExists(atPath: url.path) { try? FileManager.default.removeItem(at: url) }
            try data.write(to: url, options: .atomic)
            exportedFile = ExportedVolumeFile(url: url)
            showExportSheet = true
        } catch {
            actionError = volumeErrorText(error)
        }
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            actionError = volumeErrorText(error)
        case .success(let urls):
            guard !urls.isEmpty else { return }
            Task { await importFiles(urls) }
        }
    }

    private func importFiles(_ urls: [URL]) async {
        isImporting = true
        actionError = nil
        var used = Set(entries.map { $0.name.lowercased() })
        var errors: [String] = []
        var imported = 0
        for url in urls {
            let name = url.lastPathComponent
            guard !name.isEmpty else { continue }
            let destName = uniqueVolumeEntryName(name, in: used)
            used.insert(destName.lowercased())
            let destination = joinVolumePath(destName, in: currentPath)
            let secured = url.startAccessingSecurityScopedResource()
            do {
                _ = try await controller.uploadVolumeFile(volume: volume, path: destination, fileAt: url)
                imported += 1
            } catch {
                errors.append("\(name): \(volumeErrorText(error))")
            }
            if secured { url.stopAccessingSecurityScopedResource() }
        }
        isImporting = false
        await reload()
        if !errors.isEmpty {
            actionError = errors.joined(separator: "\n")
        } else if imported > 0 {
            showToast(loc("Импортировано: %lld", imported))
            Haptics.success()
        }
    }

    private func showToast(_ text: String) {
        withAnimation(.easeOut(duration: 0.15)) { toast = text }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            if toast == text { withAnimation(.easeIn(duration: 0.2)) { toast = nil } }
        }
    }
}

// MARK: - Лист ввода имени

private struct VolumeNameSheet: View {
    @Environment(\.dismiss) private var dismiss

    let title: String
    let placeholder: String
    let confirmTitle: String
    let initialName: String
    let onConfirm: (String) async -> String?

    @State private var name: String
    @State private var errorText: String?
    @State private var busy = false
    @FocusState private var focused: Bool

    init(
        title: String,
        placeholder: String,
        confirmTitle: String,
        initialName: String,
        onConfirm: @escaping (String) async -> String?
    ) {
        self.title = title
        self.placeholder = placeholder
        self.confirmTitle = confirmTitle
        self.initialName = initialName
        self.onConfirm = onConfirm
        self._name = State(initialValue: initialName)
    }

    private var trimmed: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title)
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(SteadColors.label)

            TextField(placeholder, text: $name)
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(SteadColors.label)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .focused($focused)
                .onSubmit { submit() }
                .padding(.horizontal, 16)
                .frame(height: 54)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(SteadColors.bg2)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(SteadColors.sep.opacity(0.6), lineWidth: 0.6)
                )
                .disabled(busy)

            if let errorText, !errorText.isEmpty {
                Text(errorText)
                    .font(SteadFont.caption)
                    .foregroundStyle(SteadColors.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)

            HStack(spacing: 10) {
                Button(loc("Отмена")) { dismiss() }
                    .buttonStyle(SecondaryButtonStyle())
                    .disabled(busy)
                Button {
                    submit()
                } label: {
                    if busy {
                        ProgressView().controlSize(.small).tint(.white)
                    } else {
                        Text(confirmTitle)
                    }
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(trimmed.isEmpty || busy)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 20)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(SteadColors.bg)
        .presentationDetents([.height(230)])
        .presentationDragIndicator(.visible)
        .onAppear { focused = true }
    }

    private func submit() {
        let value = trimmed
        guard !value.isEmpty, !busy else { return }
        busy = true
        errorText = nil
        Task {
            let error = await onConfirm(value)
            busy = false
            if let error, !error.isEmpty {
                errorText = loc(error)
            } else {
                dismiss()
            }
        }
    }
}

// MARK: - Экспорт файла

private struct VolumeExportSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
