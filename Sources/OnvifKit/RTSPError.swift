import Foundation

public enum RTSPError: Error, LocalizedError, Equatable {
    case connectFailed(String)
    case timeout(String)
    case connectionClosed
    case authenticationFailed
    case serverError(String)
    case unsupported(String)
    case badResponse(String)

    public var errorDescription: String? {
        switch self {
        case .connectFailed(let detail):
            return "Не удалось подключиться: \(detail)"
        case .timeout(let detail):
            return "Таймаут: \(detail)"
        case .connectionClosed:
            return "Соединение закрыто камерой"
        case .authenticationFailed:
            return "Неверный логин или пароль"
        case .serverError(let detail):
            return detail
        case .unsupported(let detail):
            return "Не поддерживается: \(detail)"
        case .badResponse(let detail):
            return "Некорректный ответ: \(detail)"
        }
    }
}
