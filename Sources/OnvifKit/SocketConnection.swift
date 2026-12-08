import Foundation
import Darwin

/// TCP-сокет с таймаутами. Проще и предсказуемее, чем CFStream, и без внешних зависимостей.
///
/// Закрыт замком: `close()` может прийти из другой нити, чем `read`/`write`.
final class SocketConnection {
    enum ReadResult {
        case data(Data)
        case timedOut
        case closed
    }

    private var descriptor: Int32 = -1
    /// Закрытие может прийти из другого потока (например, при освобождении клиента).
    /// Без замка номер дескриптора успевает освободиться, и запись уходит в уже
    /// закрытый или чужой сокет вместо контролируемой ошибки.
    private let lock = NSLock()

    var isOpen: Bool {
        lock.lock()
        defer { lock.unlock() }
        return descriptor >= 0
    }

    deinit {
        close()
    }

    func connect(host: String, port: Int, timeout: TimeInterval) throws {
        close()

        var hints = addrinfo(
            ai_flags: AI_ADDRCONFIG,
            ai_family: AF_UNSPEC,
            ai_socktype: SOCK_STREAM,
            ai_protocol: IPPROTO_TCP,
            ai_addrlen: 0,
            ai_canonname: nil,
            ai_addr: nil,
            ai_next: nil
        )

        var result: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, String(port), &hints, &result)
        guard status == 0, let first = result else {
            throw RTSPError.connectFailed("не удалось разрешить имя «\(host)» (код \(status))")
        }
        defer { freeaddrinfo(result) }

        var lastError = "нет адресов"
        var candidate: UnsafeMutablePointer<addrinfo>? = first
        while let info = candidate {
            candidate = info.pointee.ai_next
            do {
                try connect(to: info.pointee, timeout: timeout)
                return
            } catch let error as RTSPError {
                lastError = error.errorDescription ?? "ошибка подключения"
            }
        }

        throw RTSPError.connectFailed(lastError)
    }

    private func connect(to address: addrinfo, timeout: TimeInterval) throws {
        let fd = socket(address.ai_family, address.ai_socktype, address.ai_protocol)
        guard fd >= 0 else {
            throw RTSPError.connectFailed("socket(): \(String(cString: strerror(errno)))")
        }

        // Неблокирующий connect + select, чтобы не зависнуть на выключенной камере.
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        // ВНИМАНИЕ: connect() принимает указатель на ПЕРВЫЙ байт адреса (на сам sockaddr).
        // Нельзя брать withUnsafePointer(to: address.ai_addr) — так получается указатель
        // на хранилище опционального указателя, а не на адрес, и connect валится с EAFNOSUPPORT.
        var connected: Int32 = -1
        if let addressPointer = address.ai_addr {
            connected = Darwin.connect(fd, addressPointer, address.ai_addrlen)
        }

        if connected != 0 {
            guard errno == EINPROGRESS else {
                let message = String(cString: strerror(errno))
                Darwin.close(fd)
                throw RTSPError.connectFailed(message)
            }

            var descriptorSet = fd_set()
            fdZero(&descriptorSet)
            fdSet(fd, &descriptorSet)

            var tv = timeval(
                tv_sec: Int(timeout.rounded(.up)),
                tv_usec: 0
            )
            let ready = select(fd + 1, nil, &descriptorSet, nil, &tv)
            if ready <= 0 {
                Darwin.close(fd)
                throw RTSPError.connectFailed(ready == 0
                    ? "нет ответа за \(Int(timeout)) с — камера выключена или порт закрыт"
                    : String(cString: strerror(errno)))
            }

            var socketError: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &length)
            if socketError != 0 {
                let message = String(cString: strerror(socketError))
                Darwin.close(fd)
                throw RTSPError.connectFailed(message)
            }
        }

        _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)
        // Настройки ставим на локальный номер ДО того, как он станет виден другим
        // нитям. Иначе `close()` успевает освободить номер, `configure()` бьёт
        // уже по чужому сокету, а запись уходит в незащищённый дескриптор.
        configure(fd)
        lock.lock()
        descriptor = fd
        lock.unlock()
    }

    private func configure(_ fd: Int32) {
        var noDelay: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &noDelay, socklen_t(MemoryLayout<Int32>.size))

        // Камера закрывает соединение когда захочет. Флаг отключает SIGPIPE на
        // этой отправке: `send` возвращает -1 / EPIPE, и это обычная ошибка.
        // Важно: если камера уже прислала RST, macOS отвечает EINVAL и флаг
        // НЕ выставляется — поэтому в приложении SIGPIPE ещё и игнорируется
        // на уровне процесса (см. `OnvifrApp.init`).
        var noSignalPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignalPipe, socklen_t(MemoryLayout<Int32>.size))

        var receiveTimeout = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &receiveTimeout, socklen_t(MemoryLayout<timeval>.size))

        var sendTimeout = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &sendTimeout, socklen_t(MemoryLayout<timeval>.size))

        var keepAlive: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &keepAlive, socklen_t(MemoryLayout<Int32>.size))
    }

    func write(_ data: Data) throws {
        // Берём собственную ссылку на сокет: пока она жива, номер не может
        // достаться другому сокету, даже если `close()` придёт из другой нити.
        lock.lock()
        let fd = descriptor >= 0 ? dup(descriptor) : -1
        lock.unlock()
        guard fd >= 0 else { throw RTSPError.connectionClosed }
        defer { Darwin.close(fd) }

        try data.withUnsafeBytes { rawBuffer in
            guard var pointer = rawBuffer.baseAddress else { return }
            var remaining = rawBuffer.count
            while remaining > 0 {
                let sent = Darwin.send(fd, pointer, remaining, 0)
                if sent > 0 {
                    remaining -= sent
                    pointer = pointer.advanced(by: sent)
                } else if sent < 0 && errno == EINTR {
                    continue
                } else if sent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    throw RTSPError.timeout("сокет не принимает данные")
                } else {
                    throw RTSPError.connectionClosed
                }
            }
        }
    }

    /// Читает до `max` байт. Ждёт не дольше `SO_RCVTIMEO` (1 с).
    func read(max: Int = 65536) -> ReadResult {
        lock.lock()
        let fd = descriptor >= 0 ? dup(descriptor) : -1
        lock.unlock()
        guard fd >= 0 else { return .closed }
        defer { Darwin.close(fd) }

        var buffer = [UInt8](repeating: 0, count: max)
        while true {
            let received = Darwin.recv(fd, &buffer, max, 0)
            if received > 0 {
                return .data(Data(buffer[0..<received]))
            }
            if received == 0 {
                return .closed
            }
            switch errno {
            case EINTR:
                continue
            case EAGAIN, EWOULDBLOCK:
                return .timedOut
            default:
                return .closed
            }
        }
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        if descriptor >= 0 {
            shutdown(descriptor, SHUT_RDWR)
            Darwin.close(descriptor)
            descriptor = -1
        }
    }
}

// MARK: - fd_set для select()

private func fdZero(_ set: inout fd_set) {
    withUnsafeMutablePointer(to: &set.fds_bits) { pointer in
        pointer.withMemoryRebound(to: Int32.self, capacity: 32) { bits in
            for index in 0..<32 {
                bits[index] = 0
            }
        }
    }
}

private func fdSet(_ fd: Int32, _ set: inout fd_set) {
    let index = Int(fd) / 32
    let bit = Int32(1) << (Int(fd) % 32)
    withUnsafeMutablePointer(to: &set.fds_bits) { pointer in
        pointer.withMemoryRebound(to: Int32.self, capacity: 32) { bits in
            bits[index] |= bit
        }
    }
}
