import SwiftUI
import SteadCore

// Экран «Реестры и входы» (макет `s-registries`, требования §1.18, §2.21)
// и форма реестра (`s-registry`). Учётные данные хранит EngineController в
// Keychain; токен после сохранения в UI не возвращается — только маска.

struct RegistriesScreen: View {
    @EnvironmentObject private var controller: EngineController
    @Binding var path: [AppRoute]
    @State private var pendingDelete: RegistryAccount?
    @State private var reorderError: String?
    @State private var order: [String] = []
    @State private var editMode: EditMode = .inactive

    private struct RegistryRow: Identifiable {
        let host: String
        let account: RegistryAccount?

        var id: String { host }
        var isDockerHub: Bool {
            account?.isDockerHub ?? (host == RegistryPriority.dockerHubHost)
        }
    }

    /// Строки экрана — ровно порядок реестров (Docker Hub всегда в списке,
    /// даже без входа); учётная запись подставляется по хосту.
    private var rows: [RegistryRow] {
        let hosts = order.isEmpty ? controller.registryOrder : order
        let accounts = Dictionary(
            uniqueKeysWithValues: controller.registryAccounts.map { ($0.host, $0) }
        )
        return hosts.map { host in
            RegistryRow(host: host, account: accounts[host])
        }
    }

    /// Подпись строки реестра: для входа — логин и маска токена, для реестра
    /// без входа — «Без входа» (и http, если включён «Без TLS»).
    private func subtitle(for account: RegistryAccount) -> String {
        if account.login.isEmpty {
            return account.allowInsecure
                ? "Без входа · без TLS (http)"
                : "Без входа"
        }
        return "\(account.login) · токен \(account.maskedToken)"
    }

    var body: some View {
        List {
            Section {
                ForEach(rows) { row in
                    registryRow(row)
                }
                .onMove(perform: moveRows)
            } header: {
                Text(loc("Верхний реестр — приоритетный при поиске образов. Перетаскивайте строки, чтобы изменить порядок."))
                    .font(SteadFont.caption)
                    .foregroundStyle(SteadColors.label2)
                    .textCase(nil)
                    .fixedSize(horizontal: false, vertical: true)
            } footer: {
                if let reorderError, !reorderError.isEmpty {
                    Text(loc(reorderError))
                        .font(SteadFont.caption)
                        .foregroundStyle(SteadColors.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .scrollIndicators(.hidden)
        .steadScreenBackground()
        .padding(.bottom, 16)
        .navigationTitle("Реестры и входы")
        .navigationBarTitleDisplayMode(.inline)
        .steadSolidNavBar()
        .steadChevronBack()
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button(editMode.isEditing ? loc("Готово") : loc("Изменить")) {
                    withAnimation { editMode = editMode.isEditing ? .inactive : .active }
                }
                Button {
                    path.append(.registry(nil))
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(SteadColors.blue)
                }
                .accessibilityLabel("Добавить реестр")
            }
        }
        .onAppear {
            reorderError = nil
            order = controller.registryOrder
            controller.refreshRegistryAccounts()
        }
        .onChange(of: controller.registryOrder) { _, new in
            if order != new { order = new }
        }
        .confirmationDialog(
            "Удалить реестр?",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible,
            presenting: pendingDelete
        ) { account in
            Button("Удалить", role: .destructive) {
                _ = controller.removeRegistryCredential(server: account.host)
                pendingDelete = nil
            }
            Button("Отмена", role: .cancel) { pendingDelete = nil }
        } message: { account in
            let title = account.displayHost
            if account.login.isEmpty {
                Text(loc("Реестр %@ будет удалён. Образы останутся на устройстве.", title))
            } else {
                Text(loc("Вход для %@ будет удалён. Образы останутся на устройстве.", title))
            }
        }
        // Важно: editMode должен быть в окружении и списка, и toolbar
        // (EditButton), иначе кнопка «Изменить» переключает только себя.
        .environment(\.editMode, $editMode)
    }

    @ViewBuilder
    private func registryRow(_ row: RegistryRow) -> some View {
        if let account = row.account {
            NavigationLink(value: AppRoute.registry(account.displayHost)) {
                registryLabel(
                    host: account.displayHost,
                    subtitle: subtitle(for: account),
                    tint: row.isDockerHub ? .blue : .indigo
                )
            }
            .contextMenu {
                Button(role: .destructive) {
                    pendingDelete = account
                } label: {
                    Label("Удалить", systemImage: "trash")
                }
            }
        } else if row.isDockerHub {
            dockerHubSignedOutRow(host: row.host)
        } else {
            NavigationLink(value: AppRoute.registry(row.host)) {
                registryLabel(
                    host: row.host,
                    subtitle: "Без входа",
                    tint: .indigo
                )
            }
        }
    }

    private func registryLabel(host: String, subtitle: String, tint: GlyphTint) -> some View {
        HStack(spacing: 12) {
            GlyphTile(glyph: .cloud, tint: tint, size: .sm)
            VStack(alignment: .leading, spacing: 2) {
                Text(host)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(SteadColors.label)
                Text(subtitle)
                    .font(.system(size: 12.5))
                    .foregroundStyle(SteadColors.label2)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
    }

    private func moveRows(from source: IndexSet, to destination: Int) {
        withAnimation {
            order.move(fromOffsets: source, toOffset: destination)
        }
        Task { @MainActor in
            if let error = await controller.moveRegistry(
                fromOffsets: source,
                toOffset: destination
            ) {
                reorderError = error
                if order != controller.registryOrder { order = controller.registryOrder }
            } else {
                reorderError = nil
            }
        }
    }

    @ViewBuilder
    private func dockerHubSignedOutRow(host: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                GlyphTile(glyph: .cloud, tint: .blue, size: .sm)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Docker Hub")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(SteadColors.label)
                    Text("Не выполнен вход")
                        .font(.system(size: 12.5))
                        .foregroundStyle(SteadColors.label2)
                }
                Spacer(minLength: 0)
            }
            Button("Войти в Docker Hub") {
                path.append(.registry("docker.io"))
            }
            .buttonStyle(PrimaryButtonStyle())
        }
        .padding(14)
    }
}

/// Форма реестра: адрес, логин, токен, «Без TLS (http)», сохранить/удалить.
struct RegistryFormScreen: View {
    @EnvironmentObject private var controller: EngineController
    @Binding var path: [AppRoute]
    /// `nil` — новый реестр; иначе адрес существующего (`docker.io`, `ghcr.io`, …).
    let existingDisplayHost: String?

    @State private var server = ""
    @State private var login = ""
    @State private var token = ""
    @State private var showToken = false
    @State private var allowInsecure = false
    @State private var busy = false
    @State private var errorText: String?
    @State private var confirmDelete = false
    @State private var loaded = false

    private var existing: RegistryAccount? {
        guard let host = existingDisplayHost else { return nil }
        return controller.registryAccounts.first {
            $0.displayHost.caseInsensitiveCompare(host) == .orderedSame || $0.host.caseInsensitiveCompare(host) == .orderedSame
        }
    }

    private var isDockerHubTarget: Bool {
        existing?.isDockerHub == true || server.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "docker.io"
    }

    /// У сохранённого реестра токен уже лежит в Keychain, но в форму не
    /// возвращается: показываем маску и разрешаем сохранить без повторного ввода.
    private var hasStoredToken: Bool {
        existing.map { !$0.login.isEmpty } ?? false
    }

    private var canSave: Bool {
        let serverText = server.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !serverText.isEmpty, !busy else { return false }
        let hasLogin = !login.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasToken = !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        // Логин и токен необязательны: для реестра без входа (например ghcr.io
        // для публичных образов) сохраняется только адрес и «Без TLS». Если
        // заполнено одно поле — второе тоже нужно; Docker Hub без входа не
        // сохраняется. При редактировании сохранённого входа пустое поле
        // токена означает «оставить текущий токен».
        if hasLogin || hasToken { return hasLogin && (hasToken || hasStoredToken) }
        return !isDockerHubTarget
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                PlainSectionLabel(text: isDockerHubTarget ? "Docker Hub" : "Реестр")
                VStack(spacing: 0) {
                    if !isDockerHubTarget {
                        fieldRow(key: "Адрес") {
                            TextField("registry.example.com · 10.0.0.5:5000", text: $server)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .keyboardType(.URL)
                                .steadField()
                                .disabled(existing != nil || busy)
                        }
                        ListDivider()
                    }
                    fieldRow(key: "Логин") {
                        TextField("необязательно", text: $login)
                            .textContentType(nil)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .steadField()
                            .disabled(busy)
                    }
                    ListDivider()
                    fieldRow(key: "Токен", help: "registry-token") {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                let placeholder = hasStoredToken
                                    ? (existing?.maskedToken ?? "••••")
                                    : "необязательно"
                                Group {
                                    if showToken {
                                        TextField(placeholder, text: $token)
                                    } else {
                                        SecureField(placeholder, text: $token)
                                    }
                                }
                                .font(SteadFont.body)
                                .foregroundStyle(SteadColors.label)
                                .textContentType(nil)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                Button {
                                    showToken.toggle()
                                    Haptics.tap()
                                } label: {
                                    Image(systemName: showToken ? "eye.slash" : "eye")
                                        .font(.system(size: 15, weight: .medium))
                                        .foregroundStyle(SteadColors.label2)
                                        .frame(width: 28, height: 28)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(showToken ? "Скрыть токен" : "Показать токен")
                            }
                            .padding(.horizontal, 13)
                            .padding(.vertical, 11)
                            .background(SteadColors.searchField, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .disabled(busy)
                            if hasStoredToken {
                                Text(loc("Токен уже сохранён — оставьте поле пустым, чтобы не менять."))
                                    .font(SteadFont.caption)
                                    .foregroundStyle(SteadColors.label2)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    ListDivider()
                    Toggle(isOn: Binding(get: { allowInsecure }, set: { value in
                        allowInsecure = value
                        Haptics.tap()
                    })) {
                        Text("Без TLS (http)")
                            .font(SteadFont.body)
                            .foregroundStyle(SteadColors.label)
                    }
                    .tint(SteadColors.green)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .frame(minHeight: 46)
                    .disabled(busy)
                }
                .steadCard()

                if let errorText, !errorText.isEmpty {
                    Text(loc(errorText))
                        .font(SteadFont.caption)
                        .foregroundStyle(SteadColors.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 12)
                }

                Button {
                    save()
                } label: {
                    Text("Сохранить")
                }
                .buttonStyle(PrimaryButtonStyle(tint: canSave ? SteadColors.blue : SteadColors.bg4))
                .disabled(!canSave)
                .padding(.top, 18)

                if existing != nil {
                    Button(role: .destructive) {
                        confirmDelete = true
                    } label: {
                        Text("Удалить")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(SteadColors.red)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 13)
                    }
                    .disabled(busy)
                    .steadCard()
                    .padding(.top, 10)
                }
            }
            .padding(.horizontal, SteadMetrics.screenPadding)
            .padding(.top, 10)
            .padding(.bottom, 24)
        }
        .scrollIndicators(.hidden)
        .steadScreenBackground()
        .navigationTitle(isDockerHubTarget ? "Docker Hub" : (existing == nil ? "Новый реестр" : "Реестр"))
        .navigationBarTitleDisplayMode(.inline)
        .steadSolidNavBar()
        .steadChevronBack()
        .onAppear(perform: loadInitial)
        .confirmationDialog("Удалить реестр?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Удалить", role: .destructive) {
                guard let account = existing else { return }
                if let error = controller.removeRegistryCredential(server: account.host) {
                    errorText = error
                } else {
                    pop()
                }
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            if existing?.login.isEmpty == true {
                Text("Реестр будет удалён. Образы останутся на устройстве.")
            } else {
                Text("Вход будет удалён. Образы останутся на устройстве.")
            }
        }
    }

    @ViewBuilder
    private func fieldRow<Content: View>(key: String, help: String? = nil, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(key)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(SteadColors.label2)
                if let help {
                    HelpBadge(help: help)
                }
                Spacer()
            }
            content()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func loadInitial() {
        guard !loaded else { return }
        loaded = true
        if let account = existing {
            server = account.isDockerHub ? "docker.io" : account.displayHost
            login = account.login
            allowInsecure = account.allowInsecure
            return
        }
        if let host = existingDisplayHost {
            server = host
        }
        allowInsecure = Self.isLocalRegistry(server)
    }

    /// Локальным реестрам http предлагаем сразу (политика та же, что в OCIKit).
    private static func isLocalRegistry(_ host: String) -> Bool {
        let lower = host.lowercased()
        if lower.hasPrefix("localhost") || lower.hasPrefix("127.") || lower.hasPrefix("10.")
            || lower.hasPrefix("192.168.") || lower.hasSuffix(".local") || lower.hasPrefix("[::1]") {
            return true
        }
        if lower.hasPrefix("172."), let octet = lower.split(separator: ".").dropFirst().first,
           let second = Int(octet), (16...31).contains(second) {
            return true
        }
        return false
    }

    private func save() {
        let serverText = server.trimmingCharacters(in: .whitespacesAndNewlines)
        let loginText = login.trimmingCharacters(in: .whitespacesAndNewlines)
        let tokenText = token.trimmingCharacters(in: .whitespacesAndNewlines)
        errorText = nil
        busy = true
        Haptics.tap()
        Task { @MainActor in
            let error = await controller.saveRegistryCredential(
                server: serverText,
                login: loginText,
                token: tokenText,
                allowInsecure: allowInsecure
            )
            busy = false
            if let error {
                errorText = error
                return
            }
            token = ""
            Haptics.success()
            pop()
        }
    }

    private func pop() {
        if !path.isEmpty { path.removeLast() }
    }
}
