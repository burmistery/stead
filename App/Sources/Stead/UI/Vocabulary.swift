import Foundation

/// Пользовательский словарь: прячет внутренние детали (Docker, ВМ, QEMU,
/// Linux, гость) в том, что попадает на экран. Технический отчёт об
/// ошибке собирается из исходных логов и эту обёртку не использует.
enum SteadVocabulary {
    private static let vmWord = try? NSRegularExpression(
        pattern: "(?<![А-Яа-яЁёA-Za-z])ВМ(?![А-Яа-яЁёA-Za-z])",
        options: [.caseInsensitive]
    )
    private static let ociWord = try? NSRegularExpression(
        pattern: "\\b(OCI|QMP|runc|guest|docker)\\b",
        options: [.caseInsensitive]
    )
    /// Ссылки образов (`linuxserver/vscode:latest`, `lscr.io/linuxserver/vscode:latest`,
    /// `registry-1.docker.io/library/nginx:alpine`): их пользовательские имена
    /// заменять нельзя — «linuxserver» превращался в «системаserver», и ошибка
    /// скачивания показывала несуществующее имя образа.
    private static let imageRef = try? NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9._/-])[A-Za-z0-9][A-Za-z0-9._-]*(?::[0-9]+)?(?:/[A-Za-z0-9._-]+)+(?::[A-Za-z0-9][A-Za-z0-9._-]*)?(?:@sha256:[0-9a-f]+)?"#,
        options: []
    )

    static func category(_ raw: String) -> String {
        switch raw.lowercased() {
        case "engine", "memory", "qemu", "диагностика", "docker":
            return "ядро"
        case "linux", "guest", "console":
            return "система"
        case "golden":
            return "снимок"
        case "контейнеры", "app":
            return "приложения"
        case "образы":
            return "образы"
        case "сети":
            return "сеть"
        case "тома":
            return "тома"
        case "порты":
            return "порты"
        case "реестры":
            return "Docker Hub"
        case "диск":
            return "диск"
        case "рецепт":
            return "рецепт"
        case "store":
            return "хранилище"
        default:
            return "прочее"
        }
    }

    /// Дешёвый ранний выход: большинство строк не содержат внутренних слов.
    static func neutralize(_ text: String) -> String {
        let lower = text.lowercased()
        let triggers = ["docker", "qemu", "linux", "alpine", "containerd",
                        "контейнер", "гост", "виртуал", "oci", "qmp", "runc",
                        "qcow", "guest", "вм"]
        guard triggers.contains(where: { lower.contains($0) }) else { return text }
        var s = text
        // Сначала убираем из текста ссылки образов в плейсхолдеры: словарь не
        // должен ломать имя образа (`linuxserver/...` → `системаserver/...`).
        var protectedRefs: [String] = []
        if let imageRef {
            let matches = imageRef.matches(in: s, range: NSRange(s.startIndex..., in: s))
            for match in matches.reversed() {
                guard let range = Range(match.range, in: s) else { continue }
                let token = String(s[range])
                let marker = "\u{0002}\(protectedRefs.count)\u{0002}"
                protectedRefs.append(token)
                s.replaceSubrange(range, with: marker)
            }
        }
        let hubMarker = "\u{0001}DOCKER_HUB\u{0001}"
        let replacements: [(String, String)] = [
            ("Docker Hub", hubMarker),
            ("docker hub", hubMarker),
            ("registry-1.docker.io", hubMarker),
            ("docker.io", hubMarker),
            ("Docker Engine", "ядро"),
            ("Alpine Linux", "система"),
            ("виртуальная машина", "ядро"),
            ("виртуальной машине", "ядре"),
            ("виртуальную машину", "ядро"),
            ("виртуальной машины", "ядра"),
            ("контейнерами", "приложениями"),
            ("контейнерах", "приложениях"),
            ("контейнерам", "приложениям"),
            ("контейнеров", "приложений"),
            ("контейнером", "приложением"),
            ("контейнере", "приложении"),
            ("контейнеру", "приложению"),
            ("контейнера", "приложения"),
            ("контейнеры", "приложения"),
            ("контейнер", "приложение"),
            ("Контейнерами", "Приложениями"),
            ("Контейнеров", "Приложений"),
            ("Контейнер", "Приложение"),
            ("гостевого", "системного"),
            ("гостевой", "системный"),
            ("гостевая", "системная"),
            ("гостевую", "системную"),
            ("гостевых", "системных"),
            ("гость", "система"),
            ("гостя", "системы"),
            ("гостю", "системе"),
            ("гостем", "системой"),
            ("госте", "системе"),
            ("containerd", "хранилище образов"),
            ("Docker", "ядро"),
            ("docker", "ядро"),
            ("QEMU", "ядро"),
            ("qemu", "ядро"),
            ("Linux", "система"),
            ("linux", "система"),
            ("Alpine", "система"),
            ("alpine", "система"),
            ("qcow2", "снимок"),
            ("visualvm", "вид"),
        ]
        for (from, to) in replacements {
            if s.contains(from) {
                s = s.replacingOccurrences(of: from, with: to)
            }
        }
        if let vmWord {
            s = vmWord.stringByReplacingMatches(
                in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "ядро"
            )
        }
        if let ociWord {
            s = ociWord.stringByReplacingMatches(
                in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "ядро"
            )
        }
        s = s.replacingOccurrences(of: hubMarker, with: "Docker Hub")
        for (index, token) in protectedRefs.enumerated() {
            s = s.replacingOccurrences(of: "\u{0002}\(index)\u{0002}", with: token)
        }
        return s
    }
}
