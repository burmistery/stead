import SwiftUI
import SteadCore
import DockerAPIKit

// MARK: - Редактор файла тома

struct VolumeEditorScreen: View {
    @EnvironmentObject private var controller: EngineController
    let volume: String
    let path: String
    @Binding var pathStack: [AppRoute]

    @State private var text = ""
    @State private var original = ""
    @State private var loading = true
    @State private var loadError: String?
    @State private var saveError: String?
    @State private var saving = false
    @State private var savedToast = false

    private var dirty: Bool { text != original }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(path)
                    .font(SteadFont.monoSmall)
                    .foregroundStyle(SteadColors.label2)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                Text(SteadFormat.bytes(Int64(text.utf8.count)))
                    .font(SteadFont.small)
                    .foregroundStyle(SteadColors.label3)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)

            if loading {
                Spacer()
                ProgressView("Читаю файл…")
                Spacer()
            } else if let loadError {
                Spacer()
                Text(loadError)
                    .font(SteadFont.caption)
                    .foregroundStyle(SteadColors.red)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                Spacer()
            } else {
                TextEditor(text: $text)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(SteadColors.label)
                    .scrollContentBackground(.hidden)
                    .background(Color(hex: 0x0c0c10))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
            }

            if let saveError, !saveError.isEmpty {
                Text(saveError)
                    .font(SteadFont.caption)
                    .foregroundStyle(SteadColors.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
            }
        }
        // Плавающая панель вкладок перекрывает низ экрана: заканчиваем поле
        // редактора выше неё, чтобы последние строки файла не уходили под кнопки.
        .padding(.bottom, 96)
        .background(SteadColors.bg)
        .navigationTitle((path as NSString).lastPathComponent)
        .navigationBarTitleDisplayMode(.inline)
        .steadSolidNavBar()
        .steadChevronBack()
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await save() }
                } label: {
                    if saving { ProgressView().controlSize(.small) } else { Text("Сохранить") }
                }
                .disabled(!dirty || saving || loading || loadError != nil)
            }
        }
        .overlay(alignment: .bottom) {
            if savedToast { ToastView(text: "Сохранено") }
        }
        .task { await load() }
    }

    private func load() async {
        loading = true
        loadError = nil
        do {
            let data = try await controller.readVolumeFile(volume: volume, path: path)
            guard let decoded = String(data: data, encoding: .utf8) else {
                loadError = "Файл не текстовый — открыть в редакторе нельзя"
                loading = false
                return
            }
            text = decoded
            original = decoded
        } catch {
            loadError = (error as? DockerClientError)?.description ?? error.localizedDescription
        }
        loading = false
    }

    private func save() async {
        saving = true
        saveError = nil
        do {
            _ = try await controller.writeVolumeFile(volume: volume, path: path, data: Data(text.utf8))
            original = text
            savedToast = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { savedToast = false }
        } catch {
            saveError = (error as? DockerClientError)?.description ?? error.localizedDescription
        }
        saving = false
    }
}
