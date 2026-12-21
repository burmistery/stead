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
    @State private var dragHost: String?
    @State private var dragStartOrder: [String] = []
    @State private var rowFrames: [String: CGRect] = [:]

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
                        .background(
                            GeometryReader { proxy in
                                Color.clear.preference(
                                    key: RegistryRowFramesKey.self,
                                    value: [row.id: proxy.frame(in: .named("registryList"))]
                                )
                            }
                        )
                }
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
        .coordinateSpace(name: "registryList")
        .onPreferenceChange(RegistryRowFramesKey.self) { rowFrames = $0 }
        .padding(.bottom, 16)
        .navigationTitle("Реестры и входы")
        .navigationBarTitleDisplayMode(.inline)
        .steadSolidNavBar()
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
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
    }

    @ViewBuilder
    private func registryRow(_ row: RegistryRow) -> some View {
        if let account = row.account {
            HStack(spacing: 8) {
                Button {
                    guard !PageSwipeDragLock.shared.tapsSuppressed else { return }
                    path.append(.registry(account.displayHost))
                } label: {
                    rowContent(
                        host: account.displayHost,
                        subtitle: subtitle(for: account),
                        tint: row.isDockerHub ? .blue : .indigo
                    )
                }
                .buttonStyle(.plain)
                reorderHandle(row.host)
            }
            .contextMenu {
                Button(role: .destructive) {
                    pendingDelete = account
                } label: {
                    Label("Удалить", systemImage: "trash")
                }
            }
        } else if row.isDockerHub {
            HStack(alignment: .top, spacing: 8) {
                dockerHubSignedOutRow(host: row.host)
                    .frame(maxWidth: .infinity, alignment: .leading)
                reorderHandle(row.host)
            }
        } else {
            HStack(spacing: 8) {
                Button {
                    guard !PageSwipeDragLock.shared.tapsSuppressed else { return }
                    path.append(.registry(row.host))
                } label: {
                    rowContent(host: row.host, subtitle: "Без входа", tint: .indigo)
                }
                .buttonStyle(.plain)
                reorderHandle(row.host)
            }
        }
    }

    private func rowContent(host: String, subtitle: String, tint: GlyphTint) -> some View {
        HStack(spacing: 12) {
            registryLabel(host: host, subtitle: subtitle, tint: tint)
            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(SteadColors.label3)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    /// Ручка перетаскивания — горизонтальные полоски справа в строке (как в
    /// макете `s-registries`). Тянется сразу за ручку, без режима правки и без
    /// долгого нажатия на строку; тап по строке открывает форму реестра.
    private func reorderHandle(_ host: String) -> some View {
        Image(systemName: "line.3.horizontal")
            .font(.system(size: 17, weight: .medium))
            .foregroundStyle(dragHost == host ? SteadColors.label : SteadColors.label3)
            .frame(width: 32, height: 38)
            .contentShape(Rectangle())
            .accessibilityLabel("Перетащить реестр")
            .accessibilityAddTraits(.isButton)
            .highPriorityGesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .named("registryList"))
                    .onChanged { value in
                        handleDragChanged(host: host, y: value.location.y)
                    }
                    .onEnded { _ in
                        handleDragEnded()
                    }
            )
    }

    private func handleDragChanged(host: String, y: CGFloat) {
        if dragHost == nil {
            dragHost = host
            dragStartOrder = rows.map(\.host)
            Haptics.tap()
        }
        guard dragHost == host else { return }
        let current = rows.map(\.host)
        guard let currentIndex = current.firstIndex(of: host) else { return }
        var target = 0
        for other in current where other != host {
            if let frame = rowFrames[other], frame.midY < y { target += 1 }
        }
        guard target != currentIndex else { return }
        if order.isEmpty { order = current }
        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
            order.move(
                fromOffsets: IndexSet(integer: currentIndex),
                toOffset: target > currentIndex ? target + 1 : target
            )
        }
        Haptics.tap()
    }

    private func handleDragEnded() {
        guard let host = dragHost else { return }
        dragHost = nil
        let start = dragStartOrder
        dragStartOrder = []
        let final = rows.map(\.host)
        guard let from = start.firstIndex(of: host),
              let to = final.firstIndex(of: host),
              from != to else { return }
        let source = IndexSet(integer: from)
        let destination = to > from ? to + 1 : to
        Task { @MainActor in
            if let error = await controller.moveRegistry(fromOffsets: source, toOffset: destination) {
                reorderError = error
                order = controller.registryOrder
            } else {
                reorderError = nil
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

private struct RegistryRowFramesKey: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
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
