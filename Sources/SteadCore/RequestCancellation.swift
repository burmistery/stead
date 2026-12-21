import Foundation

/// Отмена запроса вызывающим Task (например, устаревший resize TTY, который
/// UI заменил новым). URLSession кидает `NSURLErrorDomain -999`, и это не
/// ошибка терминала — показывать её пользователю нельзя.
public enum RequestCancellation {
    public static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled
    }
}
