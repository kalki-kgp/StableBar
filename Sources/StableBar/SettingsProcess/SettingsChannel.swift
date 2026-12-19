import Foundation

/// A private two-way connection between the bar and the Settings it opened: a pair of connected sockets, one of which
/// Settings gets as its standard input. Messages arrive in order, and each end hears when the other is gone.
final class SettingsChannel: @unchecked Sendable {
    private let socket: Int32
    private let writing = DispatchQueue(label: "org.stablebar.settings.write")
    private let reading = DispatchQueue(label: "org.stablebar.settings.read")
    private var reader: DispatchSourceRead?
    private var received = Data()
    /// Used on the writing queue, so nothing is written to a descriptor that has closed.
    private var isClosed = false

    /// Takes over `socket`, which closes with the channel.
    init(socket: Int32) {
        self.socket = socket
        _ = fcntl(socket, F_SETFD, FD_CLOEXEC)
        _ = fcntl(socket, F_SETNOSIGPIPE, 1)
    }

    static func pair() throws -> (SettingsChannel, FileHandle) {
        var ends: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0 else { throw CommandFailure(message: String(cString: strerror(errno))) }
        _ = fcntl(ends[1], F_SETFD, FD_CLOEXEC)
        return (SettingsChannel(socket: ends[0]), FileHandle(fileDescriptor: ends[1], closeOnDealloc: true))
    }

    /// The channel Settings was started with, which no command it runs inherits; nil when something else started it.
    static func inherited() -> SettingsChannel? {
        var type: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(STDIN_FILENO, SOL_SOCKET, SO_TYPE, &type, &size) == 0 else { return nil }
        let socket = fcntl(STDIN_FILENO, F_DUPFD_CLOEXEC, 3)
        guard socket >= 0 else { return nil }
        let null = open("/dev/null", O_RDONLY)
        dup2(null, STDIN_FILENO)
        Darwin.close(null)
        return SettingsChannel(socket: socket)
    }

    func send<Message: Encodable>(_ message: Message) {
        guard let body = try? Self.encoder.encode(message) else { return }
        var frame = withUnsafeBytes(of: UInt32(body.count).bigEndian) { Data($0) }
        frame.append(body)
        writing.async { [self] in
            if isClosed { return }
            frame.withUnsafeBytes { bytes in
                var sent = 0
                while sent < bytes.count {
                    let count = write(socket, bytes.baseAddress! + sent, bytes.count - sent)
                    if count < 0, errno == EINTR { continue }
                    guard count > 0 else { return }
                    sent += count
                }
            }
        }
    }

    /// Waits until everything sent has left this process, such as before it quits.
    func finishSending() { writing.sync {} }

    /// Waits for the next message, before `listen`.
    func next<Message: Decodable>(_ type: Message.Type) -> Message? {
        while true {
            if let body = nextBody() { return try? Self.decoder.decode(type, from: body) }
            guard readMore() else { return nil }
        }
    }

    /// Hands over the messages that arrived together, then calls `closed` once the other end is gone.
    func listen<Message: Decodable & Sendable>(_ type: Message.Type, messages: @escaping @MainActor ([Message]) -> Void,
                                               closed: @escaping @MainActor () -> Void) {
        let reader = DispatchSource.makeReadSource(fileDescriptor: socket, queue: reading)
        reader.setEventHandler { [weak self] in
            guard let self else { return }
            let open = readMore()
            var arrived: [Message] = []
            while let body = nextBody() {
                do { arrived.append(try Self.decoder.decode(type, from: body)) }
                catch { FileHandle.standardError.write(Data("StableBar: a message between Settings and the bar couldn't be read: \(error)\n".utf8)) }
            }
            if !arrived.isEmpty { DispatchQueue.main.async { [arrived] in MainActor.assumeIsolated { messages(arrived) } } }
            if !open {
                self.reader?.cancel()
                DispatchQueue.main.async { MainActor.assumeIsolated { closed() } }
            }
        }
        reader.setCancelHandler { [writing, socket, weak self] in
            writing.async {
                self?.isClosed = true
                Darwin.close(socket)
            }
        }
        self.reader = reader
        reader.resume()
    }

    private func readMore() -> Bool {
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = read(socket, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            if count > 0 { received.append(contentsOf: buffer[..<count]) }
            return count > 0
        }
    }

    private func nextBody() -> Data? {
        guard received.count >= 4 else { return nil }
        let length = received.prefix(4).reduce(0) { $0 << 8 | Int($1) }
        guard received.count >= 4 + length else { return nil }
        let body = Data(received.dropFirst(4).prefix(length))
        received = Data(received.dropFirst(4 + length))
        return body
    }

    /// Ends the connection, which the other end hears at once.
    func close() { shutdown(socket, SHUT_RDWR) }

    deinit {
        if let reader { reader.cancel() } else { Darwin.close(socket) }
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        return encoder
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        return decoder
    }
}

/// Calls `act` now and again, on the main queue's next pass, whenever something it read has changed.
@MainActor
final class ChangeFollower {
    private var act: (() -> Void)?
    private var scheduled = false
    private let pause: Duration?

    /// With `pause`, at most once in that time, for values that change many times a second.
    init(pause: Duration? = nil, _ act: @escaping () -> Void) {
        self.pause = pause
        self.act = act
        run()
    }

    func stop() { act = nil }

    private func run() {
        scheduled = false
        guard let act else { return }
        withObservationTracking(act) { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.schedule() } }
        }
    }

    private func schedule() {
        guard !scheduled, act != nil else { return }
        scheduled = true
        guard let pause else { return run() }
        Task {
            try? await Task.sleep(for: pause)
            run()
        }
    }
}
