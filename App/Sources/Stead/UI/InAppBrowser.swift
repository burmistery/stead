// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import SteadCore
import SwiftUI
import UIKit
import WebKit

/// Что открывает встроенный браузер.
///
/// `url` — адрес окна браузера: у приложений это всегда `localhost`, а не IP
/// из локальной сети, иначе сайт ругается на https по чужому имени.
/// `shareText` — адрес с локальным IP для «Поделиться» и QR-кода.
struct BrowserTarget: Identifiable {
    let id = UUID()
    var title: String = ""
    let url: URL
    var shareText: String? = nil
    /// Строка приложения: QR-лист по ней предлагает включить доступ с других
    /// устройств, если он выключен.
    var containerRowID: String? = nil
}

/// Слова встроенного браузера.
enum BrowserText {
    static let done = "Готово"
    static let reload = "Обновить"
    static let back = "Назад"
    static let forward = "Вперёд"
    static let share = "Поделиться"
    static let retry = "Повторить"
    static let serviceUnavailable = "Приложение не отвечает. Проверьте, что оно запущено."
    static let pageFailed = "Страница не открылась"
}

/// Одна открытая страница: `WKWebView` и его состояние.
///
/// Живёт ровно столько, сколько окно браузера: закрытие окна освобождает
/// память (гость занимает около 2 ГБ, лишний процесс WebKit не нужен).
@MainActor
final class InAppBrowserModel: NSObject, ObservableObject {
    let target: BrowserTarget
    let webView: WKWebView

    @Published private(set) var title: String
    @Published private(set) var address: String
    @Published private(set) var isLoading = false
    @Published private(set) var progress: Double = 0
    @Published private(set) var errorText: String?
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false

    private var observations: [NSKeyValueObservation] = []

    init(target: BrowserTarget) {
        self.target = target
        self.title = target.title
        self.address = Self.displayAddress(target.url)
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        self.webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.scrollView.keyboardDismissMode = .interactive
        observe()
        webView.load(URLRequest(url: target.url))
    }

    /// Адрес для капсулы: без схемы, с портом и путём, без одноразового `_stead`.
    nonisolated static func displayAddress(_ url: URL) -> String {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = components.host, !host.isEmpty else {
            return url.absoluteString
        }
        let port = components.port.map { ":\($0)" } ?? ""
        let path = components.path == "/" ? "" : components.path
        return "\(host)\(port)\(path)"
    }

    var shareText: String {
        if let share = target.shareText, !share.isEmpty { return share }
        return webView.url?.absoluteString ?? target.url.absoluteString
    }

    func reload() {
        errorText = nil
        isLoading = true
        webView.reload()
    }

    func retry() {
        errorText = nil
        isLoading = true
        if webView.url == nil {
            webView.load(URLRequest(url: target.url))
        } else {
            webView.reload()
        }
    }

    func goBack() {
        guard webView.canGoBack else { return }
        webView.goBack()
    }

    func goForward() {
        guard webView.canGoForward else { return }
        webView.goForward()
    }

    func stopLoading() {
        webView.stopLoading()
    }

    private func observe() {
        observations = [
            webView.observe(\.title, options: [.new]) { [weak self] _, change in
                let value = change.newValue.flatMap { $0 } ?? ""
                Task { @MainActor in
                    guard let self, !value.isEmpty else { return }
                    self.title = value
                }
            },
            webView.observe(\.url, options: [.new]) { [weak self] _, change in
                guard let url = change.newValue else { return }
                guard let resolved = url else { return }
                let text = Self.displayAddress(resolved)
                Task { @MainActor in self?.address = text }
            },
            webView.observe(\.canGoBack, options: [.new]) { [weak self] _, change in
                let value = change.newValue ?? false
                Task { @MainActor in self?.canGoBack = value }
            },
            webView.observe(\.canGoForward, options: [.new]) { [weak self] _, change in
                let value = change.newValue ?? false
                Task { @MainActor in self?.canGoForward = value }
            },
            webView.observe(\.estimatedProgress, options: [.new]) { [weak self] _, change in
                let value = change.newValue ?? 0
                Task { @MainActor in self?.progress = value }
            },
            webView.observe(\.isLoading, options: [.new]) { [weak self] _, change in
                let value = change.newValue ?? false
                Task { @MainActor in self?.isLoading = value }
            }
        ]
    }

    /// Текст ошибки — про действие, без доменов `NSURLError` и префиксов.
    static func message(for error: Error) -> String {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorCannotConnectToHost,
                 NSURLErrorCannotFindHost,
                 NSURLErrorTimedOut,
                 NSURLErrorNetworkConnectionLost,
                 NSURLErrorNotConnectedToInternet:
                return BrowserText.serviceUnavailable
            default:
                break
            }
        }
        return BrowserText.pageFailed
    }
}

extension InAppBrowserModel: WKNavigationDelegate {
    /// Внутри окна ходят только http/https-страницы; остальные схемы
    /// (`mailto:`, `tel:`, приложение сервиса) отдаём системе.
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction
    ) async -> WKNavigationActionPolicy {
        guard let url = navigationAction.request.url else { return .allow }
        // Ограничения решаем только для основной страницы: iframe и подгрузки
        // внутри сервиса должны идти в окне как обычно.
        guard navigationAction.targetFrame?.isMainFrame ?? true else { return .allow }
        let scheme = url.scheme?.lowercased() ?? ""
        switch scheme {
        case "http", "https", "about", "data", "blob":
            return .allow
        default:
            _ = await UIApplication.shared.open(url)
            return .cancel
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        isLoading = true
        errorText = nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoading = false
        errorText = nil
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain, ns.code == NSURLErrorCancelled { return }
        isLoading = false
        errorText = Self.message(for: error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain, ns.code == NSURLErrorCancelled { return }
        isLoading = false
        errorText = Self.message(for: error)
    }
}

/// Окно встроенного браузера: своя шапка с адресом, страница на `WKWebView`
/// и нижняя панель «Назад / Вперёд / Поделиться».
///
/// Адрес окна — `localhost` (у приложений): сайт не спотыкается о https по
/// IP из локальной сети. «Поделиться» отдаёт адрес с локальным IP и QR-код
/// (тот же лист `QRShareSheet`), чтобы приложение можно было открыть с
/// другого устройства.
struct InAppBrowserSheet: View {
    let target: BrowserTarget
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var controller: EngineController
    @StateObject private var model: InAppBrowserModel
    @State private var showShare = false

    init(target: BrowserTarget) {
        self.target = target
        _model = StateObject(wrappedValue: InAppBrowserModel(target: target))
    }

    private var shareRow: ContainerRow? {
        guard let id = target.containerRowID else { return nil }
        return controller.containerRows.first { $0.id == id }
    }

    private var shareText: String {
        model.shareText
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            if model.isLoading {
                progressBar
            }
            ZStack {
                WebViewHost(webView: model.webView)
                if let error = model.errorText {
                    errorState(error)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            bottomBar
        }
        .background(SteadColors.bg.ignoresSafeArea())
        .sheet(isPresented: $showShare) {
            QRShareSheet(title: target.title, text: shareText, containerRow: shareRow)
                .environmentObject(controller)
        }
        .onDisappear {
            model.stopLoading()
        }
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            Button(BrowserText.done) {
                Haptics.tap()
                dismiss()
            }
            .font(.system(size: 16, weight: .medium))
            .foregroundStyle(SteadColors.blue)
            .buttonStyle(.plain)
            .frame(width: 76, alignment: .leading)

            Spacer(minLength: 0)

            addressPill

            Spacer(minLength: 0)

            Button {
                Haptics.tap()
                model.reload()
            } label: {
                Image(systemName: Glyph.refresh.systemName)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(SteadColors.label)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(width: 76, alignment: .trailing)
            .accessibilityLabel(Text(BrowserText.reload))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private var addressPill: some View {
        HStack(spacing: 6) {
            Image(systemName: "lock.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(SteadColors.label2)
            Text(model.address)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(SteadColors.label)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(maxWidth: 230)
        .background(SteadColors.bg2, in: Capsule())
        .overlay(
            Capsule().strokeBorder(SteadColors.sep.opacity(0.35), lineWidth: 0.5)
        )
    }

    private var progressBar: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Rectangle().fill(SteadColors.sep.opacity(0.25))
                Rectangle()
                    .fill(SteadColors.blue)
                    .frame(width: geo.size.width * max(0.06, min(1, model.progress)))
            }
        }
        .frame(height: 2)
        .animation(.easeOut(duration: 0.2), value: model.progress)
    }

    private var bottomBar: some View {
        HStack(spacing: 0) {
            barButton(
                glyph: "chevron.backward",
                label: BrowserText.back,
                enabled: model.canGoBack
            ) {
                Haptics.tap()
                model.goBack()
            }
            barButton(
                glyph: "chevron.forward",
                label: BrowserText.forward,
                enabled: model.canGoForward
            ) {
                Haptics.tap()
                model.goForward()
            }
            barButton(
                glyph: Glyph.share.systemName,
                label: BrowserText.share,
                enabled: true
            ) {
                Haptics.tap()
                showShare = true
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 4)
        .background(SteadColors.bg)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(SteadColors.sep.opacity(0.35))
                .frame(height: 0.5)
        }
    }

    private func barButton(
        glyph: String,
        label: String,
        enabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: glyph)
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(enabled ? SteadColors.label : SteadColors.label3)
                .frame(maxWidth: .infinity)
                .frame(height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(Text(label))
    }

    private func errorState(_ key: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: Glyph.warn.systemName)
                .font(.system(size: 34, weight: .semibold))
                .foregroundStyle(SteadColors.orange)
            Text(loc(key))
                .font(SteadFont.sub)
                .foregroundStyle(SteadColors.label)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)
            Button(BrowserText.retry) {
                Haptics.tap()
                model.retry()
            }
            .buttonStyle(SecondaryButtonStyle())
            .frame(maxWidth: 200)
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(SteadColors.bg)
    }
}

/// `WKWebView` живёт в модели, а не в представлении: здесь только адрес уже
/// готового экземпляра.
private struct WebViewHost: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> WKWebView {
        webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
