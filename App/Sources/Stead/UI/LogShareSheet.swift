import SwiftUI
import UIKit
import SteadCore

// «Поделиться» журналом: текст или ZIP-файл — через системный лист iOS,
// чтобы можно было отправить в приложение или скопировать в буфер.
// ZIP собирается существующим писателем DiagnosticsBundle (Store + CRC32).

enum LogShareKind {
    case text(String)
    case zip(URL)
}

struct LogSharePayload: Identifiable {
    let id = UUID()
    let kind: LogShareKind
}

struct LogShareSheet: UIViewControllerRepresentable {
    let payload: LogSharePayload

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let items: [Any]
        switch payload.kind {
        case .text(let text):
            items = [text]
        case .zip(let url):
            items = [url]
        }
        return UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

enum LogShareBuilder {
    /// Собрать ZIP с одним текстовым файлом журнала во временной папке.
    static func zipURL(text: String, fileName: String) -> URL? {
        var bundle = DiagnosticsBundle()
        bundle.add(text: text, path: fileName)
        guard let data = try? bundle.zipData() else { return nil }
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent("stead-share", isDirectory: true)
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            return nil
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let url = directory.appendingPathComponent("stead-\(formatter.string(from: Date())).zip")
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }
}
