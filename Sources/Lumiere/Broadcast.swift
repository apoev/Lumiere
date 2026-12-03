import AppKit
import CoreImage
import Darwin
import Foundation
import ImageIO

/// Компьютер остаётся плеером: звук играет здесь, телефон показывает картинку и шлёт команды.
final class BroadcastController: ObservableObject {
    static let shared = BroadcastController()

    @Published private(set) var isRunning = false

    private var server: BroadcastServer?
    private var wake: NSObjectProtocol?

    private init() {}

    func toggle() {
        if isRunning {
            stop()
        } else {
            start()
        }
    }

    func start() {
        guard !isRunning else { return }
        guard PlayerModel.current?.engine != nil else {
            PlayerModel.current?.status = "Для трансляции нужен установленный VLC"
            return
        }
        let server = BroadcastServer()
        guard let page = server.start() else {
            PlayerModel.current?.status = "Не удалось начать трансляцию"
            return
        }
        self.server = server
        wake = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled, .idleDisplaySleepDisabled],
            reason: "Трансляция Lumiere"
        )
        isRunning = true
        PlayerModel.current?.status = nil
        NSWorkspace.shared.open(page)
    }

    func stop() {
        let work = {
            self.server?.stop()
            self.server = nil
            if let wake = self.wake {
                ProcessInfo.processInfo.endActivity(wake)
                self.wake = nil
            }
            self.isRunning = false
        }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }
}

/// Короткий архив кадров и локальная страница для телефона в той же сети.
private enum BroadcastLink {
    static let port: UInt16 = 47631
    /// Одно имя для всех компьютеров. Его объявляет тот, у кого сейчас включена трансляция.
    static let sharedHost = "lumiere.local"
    /// Один ключ во всех копиях программы, поэтому сохранённая ссылка не зависит от компьютера.
    static let sharedToken = "237fec3f3dbd43c087aea633c35d80ef"
    private static let keyName = "lumiere.broadcastKey"

    /// Прежняя ссылка с ключом этого компьютера продолжает открывать его, пока ярлык не заменён.
    static var legacyToken: String? {
        guard let saved = UserDefaults.standard.string(forKey: keyName), saved.count >= 16 else { return nil }
        return saved == sharedToken ? nil : saved
    }
}

private final class BroadcastServer {
    private(set) var port: UInt16 = 0

    private let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("lumiere-broadcast", isDirectory: true)
    private let queue = DispatchQueue(label: "lumiere.broadcast.http")
    private let clients = DispatchQueue(label: "lumiere.broadcast.clients", attributes: .concurrent)
    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var source: DispatchSourceRead?
    private var sharedName: BroadcastSharedName?
    private var serving = false
    private var lag = 0.0
    private var frames: [Shot] = []
    private var nextSeq: UInt32 = 1
    private var generation: UInt32 = 1
    private var arrivedPath: String?
    private var connectHTML = Data()
    private var iconPNG = Data()

    private struct Shot {
        var seq: UInt32
        var generation: UInt32
        var taken: TimeInterval
        var data: Data
    }

    func start() -> URL? {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            return nil
        }
        guard openListen() else { return nil }
        claimSharedName()
        iconPNG = Self.homeIcon()
        connectHTML = BroadcastPage.connect(watchURL: watchURL, qr: watchURL.flatMap(Self.qrPNG))
        signal(SIGPIPE, SIG_IGN)
        PlayerModel.current?.engine?.onSnapshot = { [weak self] path in
            self?.noteArrived(path)
        }
        setServing(true)
        let thread = Thread { [weak self] in
            self?.captureLoop()
        }
        thread.name = "lumiere.broadcast.capture"
        thread.start()
        let fd = listenFD
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.acceptClients()
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        self.source = source
        source.resume()
        return URL(string: "http://127.0.0.1:\(port)/")
    }

    func stop() {
        releaseSharedName()
        setServing(false)
        let source = self.source
        self.source = nil
        source?.cancel()
        if Thread.isMainThread {
            PlayerModel.current?.engine?.onSnapshot = nil
        } else {
            DispatchQueue.main.async {
                PlayerModel.current?.engine?.onSnapshot = nil
            }
        }
        try? FileManager.default.removeItem(at: directory)
    }

    private var watchURL: URL? {
        guard port > 0, Self.lanEndpoint() != nil else { return nil }
        return URL(string: "http://\(BroadcastLink.sharedHost):\(port)/watch?k=\(BroadcastLink.sharedToken)")
    }

    private func captureLoop() {
        var serial = 0
        var lastMarker = ""
        var pausedAt = -1.0
        var lastMediaTime = -1.0
        while isServing() {
            let live = liveState()
            if live.marker != lastMarker {
                lastMarker = live.marker
                pausedAt = -1
                lastMediaTime = -1
                clearFrames()
            }
            guard live.hasVideo else {
                Thread.sleep(forTimeInterval: 0.25)
                continue
            }
            if lastMediaTime >= 0, abs(live.time - lastMediaTime) > 1.1 {
                clearFrames()
                pausedAt = -1
            }
            lastMediaTime = live.time
            if live.playing {
                pausedAt = -1
            } else if abs(live.time - pausedAt) < 0.25, hasFrames() {
                Thread.sleep(forTimeInterval: 0.2)
                continue
            }
            if serial % 30 == 0 { sweepOldShots() }
            let started = Date()
            serial += 1
            let path = directory.appendingPathComponent("shot-\(serial).jpg").path
            clearArrived()
            let ok = onMain { PlayerModel.current?.engine?.takeSnapshot(to: path) ?? false }
            if ok, let raw = waitForShot(since: started), let jpeg = Self.jpeg(from: raw) {
                store(jpeg)
                if !live.playing { pausedAt = live.time }
            }
            let budget = live.playing ? 0.07 : 0.2
            let spent = Date().timeIntervalSince(started)
            if spent < budget {
                Thread.sleep(forTimeInterval: budget - spent)
            }
        }
    }

    private func liveState() -> (hasVideo: Bool, playing: Bool, time: Double, marker: String) {
        onMain {
            let model = PlayerModel.current
            let marker = "\(model?.currentIndex ?? -1)|\(model?.currentTitle ?? "")"
            return (model?.hasVideo == true, model?.isPlaying == true, model?.currentTime ?? 0, marker)
        }
    }

    private func waitForShot(since: Date) -> Data? {
        let deadline = Date().addingTimeInterval(0.6)
        while Date() < deadline {
            if let path = lockedArrived(),
               let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
               data.count > 200 {
                try? FileManager.default.removeItem(atPath: path)
                clearArrived()
                return data
            }
            if let path = newestFile(since: since), let data = stableRead(path) {
                try? FileManager.default.removeItem(atPath: path)
                return data
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return nil
    }

    private func stableRead(_ path: String) -> Data? {
        let url = URL(fileURLWithPath: path)
        guard let first = try? Data(contentsOf: url), first.count > 200 else { return nil }
        Thread.sleep(forTimeInterval: 0.015)
        guard let second = try? Data(contentsOf: url), second.count == first.count else { return nil }
        return second
    }

    private func newestFile(since: Date) -> String? {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return nil }
        let cutoff = since.addingTimeInterval(-0.05)
        var best: (URL, Date)?
        for url in files {
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            guard let date, date >= cutoff else { continue }
            if best == nil || date > best!.1 {
                best = (url, date)
            }
        }
        return best?.0.path
    }

    private func sweepOldShots() {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }
        let cutoff = Date().addingTimeInterval(-4)
        for url in files {
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if date < cutoff {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    private func noteArrived(_ path: String) {
        lock.lock()
        arrivedPath = path
        lock.unlock()
    }

    private func clearArrived() {
        lock.lock()
        arrivedPath = nil
        lock.unlock()
    }

    private func lockedArrived() -> String? {
        lock.lock()
        let path = arrivedPath
        lock.unlock()
        return path
    }

    private func store(_ data: Data) {
        let now = Date().timeIntervalSinceReferenceDate
        lock.lock()
        let seq = nextSeq
        nextSeq &+= 1
        frames.append(Shot(seq: seq, generation: generation, taken: now, data: data))
        if let newest = frames.last?.taken {
            frames.removeAll { newest - $0.taken > 2.6 }
        }
        if frames.count > 56 {
            frames.removeFirst(frames.count - 56)
        }
        lock.unlock()
    }

    private func clearFrames() {
        lock.lock()
        frames.removeAll()
        generation &+= 1
        lock.unlock()
    }

    /// Кадры новее уже отданного. Телефон сам показывает их ровным ходом.
    private func frames(after seq: UInt32) -> [Shot] {
        lock.lock()
        defer { lock.unlock() }
        let fresh = frames.filter { $0.seq > seq }
        if seq == 0, fresh.count > 16 {
            return Array(fresh.suffix(16))
        }
        return fresh
    }

    private func hasFrames() -> Bool {
        lock.lock()
        let empty = frames.isEmpty
        lock.unlock()
        return !empty
    }

    /// Кадр не новее «сейчас минус сдвиг». Ноль — самый свежий, больше — дальше позади звука.
    private func frame() -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard let newest = frames.last else { return nil }
        let target = newest.taken - lag
        var chosen = frames[0]
        for shot in frames {
            if shot.taken <= target {
                chosen = shot
            } else {
                break
            }
        }
        return chosen.data
    }

    private func currentLag() -> Double {
        lock.lock()
        let value = lag
        lock.unlock()
        return value
    }

    private func setLag(_ value: Double) {
        let clamped = min(2.5, max(0, value))
        let stepped = (clamped * 10).rounded() / 10
        lock.lock()
        lag = stepped
        lock.unlock()
    }

    private func isServing() -> Bool {
        lock.lock()
        let value = serving
        lock.unlock()
        return value
    }

    private func setServing(_ value: Bool) {
        lock.lock()
        serving = value
        lock.unlock()
    }

    private func statusBody() -> Data {
        let lag = currentLag()
        let hasFrame = hasFrames()
        let fields: [String: Any] = onMain {
            let model = PlayerModel.current
            let items: [[String: Any]] = (model?.playlist ?? []).enumerated().map { offset, item in
                ["i": offset, "t": item.title]
            }
            return [
                "title": model?.currentTitle ?? "",
                "playing": model?.isPlaying ?? false,
                "time": model?.currentTime ?? 0,
                "duration": model?.duration ?? 0,
                "volume": model?.volume ?? 0,
                "muted": model?.muted ?? false,
                "lag": lag,
                "hasFrame": hasFrame,
                "cue": model?.playCueSerial ?? 0,
                "cueKind": model?.playCueKind ?? "play",
                "index": model?.currentIndex ?? -1,
                "items": items,
                "rate": model?.rate ?? 1
            ]
        }
        return (try? JSONSerialization.data(withJSONObject: fields)) ?? Data("{}".utf8)
    }

    private func perform(action: String, value: String?) {
        onMain {
            guard let model = PlayerModel.current else { return }
            switch action {
            case "toggle":
                model.togglePlay(announce: true)
            case "seek":
                if let seconds = Double(value ?? "") { model.seek(to: seconds) }
            case "skip":
                if let seconds = Double(value ?? "") { model.seek(by: seconds) }
            case "next":
                model.playAdjacent(1)
            case "prev":
                model.playAdjacent(-1)
            case "open":
                if let index = Int(value ?? "") { model.play(index: index) }
            case "volume":
                if let number = Int(value ?? "") { model.setVolume(number) }
            case "mute":
                model.toggleMute()
            case "rate":
                if let number = Float(value ?? "") { model.setRate(number) }
            case "lag":
                if let number = Double(value ?? "") { self.setLag(number) }
            default:
                break
            }
        }
    }

    private func onMain<T>(_ work: () -> T) -> T {
        if Thread.isMainThread { return work() }
        return DispatchQueue.main.sync(execute: work)
    }

    private func openListen() -> Bool {
        let port = BroadcastLink.port
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        if fd < 0 { return false }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout.size(ofValue: reuse)))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.stride)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = 0
        let bound = withUnsafePointer(to: &address) { pointer -> Int32 in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { rebound in
                Darwin.bind(fd, rebound, socklen_t(MemoryLayout<sockaddr_in>.stride))
            }
        }
        if bound == 0, Darwin.listen(fd, 8) == 0 {
            let flags = Darwin.fcntl(fd, F_GETFL)
            _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK)
            listenFD = fd
            self.port = port
            return true
        }
        Darwin.close(fd)
        return false
    }

    private func acceptClients() {
        guard isServing() else { return }
        while true {
            let client = Darwin.accept(listenFD, nil, nil)
            if client < 0 { break }
            clients.async { [weak self] in
                self?.serve(client)
            }
        }
    }

    private func serve(_ fd: Int32) {
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout.size(ofValue: one)))
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        // Слушающий сокет неблокирующий, и принятый клиент может унаследовать это.
        // Иначе read видит пустоту и обрывает браузер, хотя запрос ещё в пути.
        let flags = Darwin.fcntl(fd, F_GETFL)
        if flags >= 0 {
            _ = Darwin.fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)
        }
        let local = isLoopback(fd)
        guard let text = readRequest(fd), let line = requestLine(text) else {
            Darwin.close(fd)
            return
        }
        let request = parse(line.target)
        if request.path == "/live" {
            if authorized(request.query) {
                streamLive(fd)
            } else {
                send(fd, status: "403 Forbidden", type: "text/plain; charset=utf-8", body: Data("Нет доступа.".utf8))
            }
            return
        }
        let response = route(target: line.target, local: local)
        send(fd, status: response.status, type: response.type, body: response.body)
    }

    /// Один поток кадров. Телефон читает его непрерывно и показывает по своим часам,
    /// поэтому дрожание сети не дёргает картинку.
    private func streamLive(_ fd: Int32) {
        var timeout = timeval(tv_sec: 8, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let header = Data("HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nCache-Control: no-store\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n".utf8)
        guard writeAll(fd, header) else {
            Darwin.close(fd)
            return
        }
        var last: UInt32 = 0
        while isServing() {
            let batch = frames(after: last)
            if batch.isEmpty {
                Thread.sleep(forTimeInterval: 0.015)
                continue
            }
            var failed = false
            for shot in batch {
                if !writeChunk(fd, packet(shot)) {
                    failed = true
                    break
                }
                last = shot.seq
            }
            if failed { break }
        }
        _ = writeAll(fd, Data("0\r\n\r\n".utf8))
        Darwin.close(fd)
    }

    private func packet(_ shot: Shot) -> Data {
        var data = Data()
        appendBE(shot.seq, to: &data)
        appendBE(shot.generation, to: &data)
        appendDoubleBE(shot.taken, to: &data)
        appendBE(UInt32(shot.data.count), to: &data)
        data.append(shot.data)
        return data
    }

    private func writeChunk(_ fd: Int32, _ payload: Data) -> Bool {
        var data = Data(String(format: "%X\r\n", payload.count).utf8)
        data.append(payload)
        data.append(contentsOf: [13, 10])
        return writeAll(fd, data)
    }

    private func appendBE(_ value: UInt32, to data: inout Data) {
        var ordered = value.bigEndian
        withUnsafeBytes(of: &ordered) { data.append(contentsOf: $0) }
    }

    private func appendDoubleBE(_ value: Double, to data: inout Data) {
        var ordered = value.bitPattern.bigEndian
        withUnsafeBytes(of: &ordered) { data.append(contentsOf: $0) }
    }

    private func route(target: String, local: Bool) -> (status: String, type: String, body: Data) {
        let request = parse(target)
        switch request.path {
        case "/", "/connect":
            guard local else {
                return ("403 Forbidden", "text/plain; charset=utf-8", Data("Откройте эту страницу на компьютере.".utf8))
            }
            return ("200 OK", "text/html; charset=utf-8", connectHTML)
        case "/watch":
            guard authorized(request.query) else { return forbidden }
            return ("200 OK", "text/html; charset=utf-8", BroadcastPage.watch)
        case "/frame.jpg":
            guard authorized(request.query) else { return forbidden }
            if let frame = frame() {
                return ("200 OK", "image/jpeg", frame)
            }
            return ("204 No Content", "text/plain", Data())
        case "/status":
            guard authorized(request.query) else { return forbidden }
            return ("200 OK", "application/json; charset=utf-8", statusBody())
        case "/control":
            guard authorized(request.query) else { return forbidden }
            perform(action: request.query["action"] ?? "", value: request.query["value"])
            return ("204 No Content", "text/plain", Data())
        case "/apple-touch-icon.png", "/apple-touch-icon-precomposed.png", "/apple-touch-icon-180x180.png":
            guard !iconPNG.isEmpty else {
                return ("404 Not Found", "text/plain; charset=utf-8", Data())
            }
            return ("200 OK", "image/png", iconPNG)
        case "/favicon.ico":
            return ("204 No Content", "text/plain", Data())
        default:
            return ("404 Not Found", "text/plain; charset=utf-8", Data())
        }
    }

    private var forbidden: (status: String, type: String, body: Data) {
        ("403 Forbidden", "text/plain; charset=utf-8", Data("Нет доступа.".utf8))
    }

    private func authorized(_ query: [String: String]) -> Bool {
        let key = query["k"] ?? ""
        if key == BroadcastLink.sharedToken { return true }
        if let legacy = BroadcastLink.legacyToken, key == legacy { return true }
        return false
    }

    private func parse(_ target: String) -> (path: String, query: [String: String]) {
        let pieces = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let path = String(pieces.first ?? "/")
        var query: [String: String] = [:]
        if pieces.count == 2 {
            for pair in pieces[1].split(separator: "&") {
                let bits = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                let key = decode(String(bits.first ?? ""))
                let value = bits.count > 1 ? decode(String(bits[1])) : ""
                if !key.isEmpty { query[key] = value }
            }
        }
        return (path, query)
    }

    private func decode(_ value: String) -> String {
        let spaced = value.replacingOccurrences(of: "+", with: " ")
        return spaced.removingPercentEncoding ?? spaced
    }

    private func readRequest(_ fd: Int32) -> String? {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 2048)
        var stalls = 0
        while data.count < 8192 {
            let count = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.read(fd, base, raw.count)
            }
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                stalls += 1
                if (errno == EAGAIN || errno == EWOULDBLOCK), stalls < 3 { continue }
                break
            }
            data.append(buffer, count: count)
            if data.range(of: Data([13, 10, 13, 10])) != nil { break }
        }
        guard !data.isEmpty else { return nil }
        return String(data: data, encoding: .isoLatin1)
    }

    private func requestLine(_ text: String) -> (method: String, target: String)? {
        guard let line = text.split(separator: "\r\n", maxSplits: 1, omittingEmptySubsequences: false).first else {
            return nil
        }
        let parts = line.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        return (String(parts[0]), String(parts[1]))
    }

    private func send(_ fd: Int32, status: String, type: String, body: Data) {
        let header = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nCache-Control: no-store, no-cache, must-revalidate\r\nPragma: no-cache\r\nConnection: close\r\n\r\n"
        var bytes = Data(header.utf8)
        bytes.append(body)
        _ = writeAll(fd, bytes)
        Darwin.close(fd)
    }

    private func writeAll(_ fd: Int32, _ bytes: Data) -> Bool {
        var ok = true
        bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress, raw.count > 0 else { return }
            var sent = 0
            var stalls = 0
            while sent < raw.count {
                let wrote = Darwin.write(fd, base.advanced(by: sent), raw.count - sent)
                if wrote < 0 {
                    if errno == EINTR { continue }
                    stalls += 1
                    if (errno == EAGAIN || errno == EWOULDBLOCK), stalls < 5 { continue }
                    ok = false
                    return
                }
                if wrote == 0 {
                    ok = false
                    return
                }
                sent += wrote
            }
        }
        return ok
    }

    private func isLoopback(_ fd: Int32) -> Bool {
        var storage = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let ok = withUnsafeMutablePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getpeername(fd, $0, &length)
            }
        }
        guard ok == 0, storage.ss_family == sa_family_t(AF_INET) else { return false }
        return withUnsafePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                $0.pointee.sin_addr.s_addr == UInt32(0x7f000001).bigEndian
            }
        }
    }

    private struct LANEndpoint {
        var ip: String
        var interfaceIndex: UInt32
    }

    /// Адрес в локальной сети, на который телефон попадёт по имени lumiere.local.
    private static func lanEndpoint() -> LANEndpoint? {
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let first = pointer else { return nil }
        defer { freeifaddrs(first) }
        var wifi: LANEndpoint?
        var other: LANEndpoint?
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let item = cursor {
            cursor = item.pointee.ifa_next
            let flags = Int32(item.pointee.ifa_flags)
            if flags & IFF_UP == 0 || flags & IFF_LOOPBACK != 0 { continue }
            guard let address = item.pointee.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let length = socklen_t(address.pointee.sa_len)
            guard getnameinfo(address, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            guard isPrivate(ip) else { continue }
            let index = if_nametoindex(item.pointee.ifa_name)
            guard index > 0 else { continue }
            let endpoint = LANEndpoint(ip: ip, interfaceIndex: index)
            let name = String(cString: item.pointee.ifa_name)
            if name == "en0" {
                wifi = endpoint
            } else if other == nil, name.hasPrefix("en") {
                other = endpoint
            }
        }
        return wifi ?? other
    }

    private func claimSharedName() {
        guard let endpoint = Self.lanEndpoint() else { return }
        let claimed = BroadcastSharedName(
            host: BroadcastLink.sharedHost,
            ip: endpoint.ip,
            interfaceIndex: endpoint.interfaceIndex
        )
        if claimed.start() {
            sharedName = claimed
        }
    }

    private func releaseSharedName() {
        sharedName?.stop()
        sharedName = nil
    }

    private static func isPrivate(_ ip: String) -> Bool {
        if ip.hasPrefix("10.") || ip.hasPrefix("192.168.") { return true }
        let parts = ip.split(separator: ".")
        if parts.count >= 2, parts[0] == "172", let second = Int(parts[1]), (16...31).contains(second) {
            return true
        }
        return false
    }

    /// Квадрат без прозрачности: iPhone сам скругляет его на домашнем экране.
    private static func homeIcon() -> Data {
        guard let url = Bundle.main.url(forResource: "icon", withExtension: "png"),
              let source = NSImage(contentsOf: url),
              let cg = source.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return Data()
        }
        let pixels = 180
        guard let context = CGContext(
            data: nil,
            width: pixels,
            height: pixels,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return Data() }
        context.interpolationQuality = .high
        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: pixels, height: pixels))
        context.draw(cg, in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
        guard let image = context.makeImage() else { return Data() }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil) else {
            return Data()
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return Data() }
        return output as Data
    }

    private static func qrPNG(_ url: URL) -> Data? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(url.absoluteString.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 12, y: 12))
        let context = CIContext()
        guard let image = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        let rep = NSBitmapImageRep(cgImage: image)
        return rep.representation(using: .png, properties: [:])
    }

    private static func jpeg(from data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let isJPEG = data.count > 3 && data[0] == 0xFF && data[1] == 0xD8
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return isJPEG ? data : nil
        }
        let rendered = scale(image, maxWidth: 640) ?? image
        return encodeJPEG(rendered) ?? (isJPEG ? data : nil)
    }

    private static func scale(_ image: CGImage, maxWidth: Int) -> CGImage? {
        guard image.width > maxWidth else { return image }
        let height = max(1, Int((Double(image.height) * Double(maxWidth) / Double(image.width)).rounded()))
        guard let context = CGContext(
            data: nil,
            width: maxWidth,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: maxWidth, height: height))
        return context.makeImage()
    }

    private static func encodeJPEG(_ image: CGImage) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, "public.jpeg" as CFString, 1, nil) else {
            return nil
        }
        let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.45]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }
}

private enum BroadcastPage {
    static let watch = Data(watchMarkup.utf8)

    static func connect(watchURL: URL?, qr: Data?) -> Data {
        let picture: String
        let address: String
        let lead: String
        if let watchURL {
            let text = escape(watchURL.absoluteString)
            address = "<p class=\"url\">\(text)</p>"
            lead = "Наведите камеру один раз и сохраните ссылку. Она одинаковая на любом компьютере с Lumiere. Старые ярлыки, где в адресе имя компьютера, можно удалить. Звук остаётся на компьютере."
            if let qr {
                let encoded = qr.base64EncodedString()
                picture = "<div class=\"qr\"><img alt=\"Код для телефона\" src=\"data:image/png;base64,\(encoded)\"></div>"
            } else {
                picture = ""
            }
        } else {
            picture = ""
            address = ""
            lead = "Компьютер не видит сеть Wi‑Fi. Подключите его к той же сети, что и телефон, затем выключите трансляцию и включите снова."
        }
        let html = """
        <!DOCTYPE html>
        <html lang="ru">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta name="apple-mobile-web-app-title" content="Lumiere">
        <link rel="apple-touch-icon" sizes="180x180" href="/apple-touch-icon.png">
        <title>Трансляция Lumiere</title>
        <style>
        :root { color-scheme: dark; }
        * { box-sizing: border-box; }
        body { margin: 0; min-height: 100vh; display: flex; align-items: center; justify-content: center; background: #0c0c0e; color: #f4f4f6; font-family: -apple-system, BlinkMacSystemFont, sans-serif; }
        .card { width: min(440px, calc(100% - 32px)); text-align: center; }
        h1 { font-size: 22px; margin: 0 0 8px; letter-spacing: -0.03em; }
        p { color: rgba(255,255,255,.72); line-height: 1.45; font-size: 15px; }
        .qr { display: inline-block; background: white; padding: 16px; border-radius: 20px; margin: 8px 0 4px; }
        .qr img { width: 260px; height: 260px; display: block; }
        .url { user-select: all; word-break: break-all; background: #17171b; border-radius: 12px; padding: 12px; color: #f4f4f6; font-size: 14px; }
        .fine { font-size: 13px; }
        </style>
        </head>
        <body>
        <main class="card">
        <h1>Трансляция</h1>
        <p>\(lead)</p>
        \(picture)
        \(address)
        <p class="fine">Телефон и компьютер должны быть в одной сети. Трансляцию на компьютере всё равно нужно включить. Если страница не открывается, разрешите Lumiere входящие подключения.</p>
        </main>
        </body>
        </html>
        """
        return Data(html.utf8)
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private static let watchMarkup = """
    <!DOCTYPE html>
    <html lang="ru">
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1, minimum-scale=1, maximum-scale=1, viewport-fit=cover, user-scalable=no">
    <meta name="theme-color" content="#0c0c0e">
    <meta name="apple-mobile-web-app-capable" content="yes">
    <meta name="apple-mobile-web-app-title" content="Lumiere">
    <link rel="apple-touch-icon" sizes="180x180" href="/apple-touch-icon.png">
    <title>Lumiere</title>
    <style>
    :root { color-scheme: dark; --muted: rgba(255,255,255,.62); --accent: #bda0ff; }
    * { box-sizing: border-box; }
    html, body { margin: 0; width: 100%; height: 100%; background: #000; color: #f4f4f6; font-family: -apple-system, BlinkMacSystemFont, sans-serif; }
    body { position: fixed; inset: 0; overflow: hidden; }
    h1, #dock { transition: opacity .25s ease; }
    h1 { position: fixed; z-index: 3; top: calc(8px + env(safe-area-inset-top)); left: calc(14px + env(safe-area-inset-left)); right: calc(14px + env(safe-area-inset-right)); margin: 0; font-size: 15px; font-weight: 650; letter-spacing: -0.02em; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; text-shadow: 0 1px 8px #000; pointer-events: none; }
    #offline { position: fixed; z-index: 3; top: calc(32px + env(safe-area-inset-top)); left: calc(14px + env(safe-area-inset-left)); margin: 0; color: var(--muted); font-size: 12px; text-shadow: 0 1px 8px #000; }
    #offline[hidden] { display: none; }
    .stage { position: fixed; top: 0; left: 0; width: 100%; height: 100dvh; z-index: 1; display: flex; align-items: center; justify-content: center; background: #000; padding: env(safe-area-inset-top) env(safe-area-inset-right) env(safe-area-inset-bottom) env(safe-area-inset-left); touch-action: manipulation; user-select: none; -webkit-user-select: none; }
    @media (orientation: landscape) {
      .stage { padding-top: 0; }
      h1 { top: 8px; }
      #offline { top: 30px; }
    }
    .stage canvas { position: relative; z-index: 1; display: block; max-width: 100%; max-height: 100%; background: #000; }
    #awake { position: absolute; inset: 0; width: 100%; height: 100%; object-fit: cover; z-index: 0; pointer-events: none; }
    .wait { position: absolute; inset: 0; z-index: 2; display: flex; align-items: center; justify-content: center; color: var(--muted); font-size: 14px; pointer-events: none; }
    .wait[hidden] { display: none; }
    .cue { position: absolute; inset: 0; margin: auto; z-index: 3; width: 111px; height: 111px; border-radius: 50%; background: rgba(0,0,0,.55); display: flex; align-items: center; justify-content: center; pointer-events: none; opacity: 0; }
    .cue.run { animation: cue-grow .52s linear forwards, cue-fade .4s ease-in .12s forwards; }
    .cue.play svg { transform: translateX(3px); }
    .skip { position: absolute; top: 0; bottom: 0; z-index: 3; width: 36%; display: flex; align-items: center; pointer-events: none; }
    .skip.side-back { left: 0; justify-content: flex-start; }
    .skip.side-forward { right: 0; justify-content: flex-end; }
    .skip[hidden] { display: none; }
    .skip .flash { width: 100%; height: 72%; display: flex; flex-direction: column; align-items: center; justify-content: center; gap: 2px; color: #fff; background: rgba(0,0,0,.55); opacity: 0; }
    .skip.side-back .flash { border-radius: 0 999px 999px 0; transform-origin: left center; }
    .skip.side-forward .flash { border-radius: 999px 0 0 999px; transform-origin: right center; }
    .skip span { font-size: 28px; line-height: 1; letter-spacing: -.14em; }
    .skip b { font-size: 20px; font-weight: 700; letter-spacing: -.03em; }
    .skip.run .flash { animation: skip-flash .65s linear forwards; }
    @keyframes skip-flash { 0% { opacity: 0; transform: scale(.82); } 18% { opacity: 1; transform: scale(.94); } 100% { opacity: 0; transform: scale(1.28); } }
    @media (orientation: landscape) {
      .skip { width: min(30%, 240px); }
      .skip .flash { height: 92%; }
    }
    @keyframes cue-grow { from { transform: scale(.82); } to { transform: scale(1.55); } }
    @keyframes cue-fade { from { opacity: 1; } to { opacity: 0; } }
    body.clean h1, body.clean #dock { opacity: 0; pointer-events: none; }
    #dock { position: fixed; left: 0; right: 0; bottom: 0; z-index: 4; padding: 8px calc(8px + env(safe-area-inset-right)) calc(8px + env(safe-area-inset-bottom)) calc(8px + env(safe-area-inset-left)); background: linear-gradient(to top, rgba(0,0,0,.78), rgba(0,0,0,0)); }
    .strip { display: flex; align-items: center; gap: 2px; height: 44px; overflow-x: auto; scrollbar-width: none; }
    .strip::-webkit-scrollbar { display: none; }
    button { flex: none; appearance: none; border: 0; width: 34px; height: 34px; padding: 0; border-radius: 50%; background: transparent; color: #f4f4f6; display: flex; align-items: center; justify-content: center; touch-action: manipulation; }
    button.play { width: 40px; height: 40px; background: var(--accent); color: #1a1024; }
    button.tiny { width: 28px; font-size: 18px; font-weight: 650; }
    button.rate { width: auto; min-width: 34px; height: 28px; padding: 0 7px; border-radius: 14px; font-size: 12px; font-weight: 700; background: rgba(255,255,255,.14); }
    #rates { position: fixed; z-index: 5; left: 50%; bottom: calc(62px + env(safe-area-inset-bottom)); transform: translateX(-50%); display: flex; flex-wrap: wrap; justify-content: center; gap: 6px; width: min(280px, calc(100% - 24px)); padding: 8px; border-radius: 16px; background: rgba(20,20,24,.96); }
    #rates[hidden] { display: none; }
    #rates button { width: auto; min-width: 52px; height: 32px; padding: 0 8px; border-radius: 10px; font-size: 13px; font-weight: 700; background: rgba(255,255,255,.1); }
    #rates button.on { background: var(--accent); color: #1a1024; }
    #volume { position: fixed; z-index: 5; width: 44px; padding: 14px 0; border-radius: 22px; background: rgba(20,20,24,.96); display: flex; justify-content: center; touch-action: none; }
    #volume[hidden] { display: none; }
    #volTrack { position: relative; width: 44px; height: 140px; touch-action: none; }
    #volGroove { position: absolute; left: 18px; top: 0; bottom: 0; width: 8px; border-radius: 4px; background: rgba(255,255,255,.2); pointer-events: none; }
    #volFill { position: absolute; left: 0; right: 0; bottom: 0; height: 100%; border-radius: 4px; background: var(--accent); }
    #volTrack::after { content: ""; position: absolute; left: 13px; width: 18px; height: 18px; border-radius: 50%; background: #fff; bottom: var(--level, 100%); transform: translateY(50%); box-shadow: 0 1px 4px rgba(0,0,0,.45); pointer-events: none; }
    button svg { display: block; }
    .time { flex: none; min-width: 36px; font-size: 11px; font-variant-numeric: tabular-nums; color: var(--muted); text-align: center; }
    input[type=range] { flex: 1; min-width: 52px; accent-color: var(--accent); }
    #sheet { position: fixed; inset: 0; z-index: 6; background: rgba(0,0,0,.4); }
    #sheet[hidden] { display: none; }
    .sheet { position: absolute; left: calc(10px + env(safe-area-inset-left)); right: calc(10px + env(safe-area-inset-right)); bottom: calc(64px + env(safe-area-inset-bottom)); max-height: min(52dvh, 420px); overflow: auto; background: rgba(20,20,24,.96); border-radius: 16px; padding: 8px; }
    .sheet-head { display: flex; align-items: center; justify-content: space-between; padding: 4px 8px 8px; font-size: 13px; color: var(--muted); }
    #items { display: flex; flex-direction: column; gap: 2px; }
    #items button { width: 100%; height: auto; min-height: 40px; border-radius: 10px; justify-content: flex-start; padding: 8px 10px; text-align: left; font-size: 14px; line-height: 1.3; }
    #items button.on { background: rgba(189,160,255,.18); color: var(--accent); }
    #items .empty { margin: 8px; color: var(--muted); font-size: 14px; }
    </style>
    </head>
    <body>
    <div class="stage" id="stage">
      <video id="awake" playsinline webkit-playsinline loop preload="auto"></video>
      <canvas id="pic"></canvas>
      <div class="wait" id="waiting">Ждём картинку…</div>
      <div class="cue" id="cue"></div>
      <div class="skip side-back" id="skipBack" hidden><div class="flash"><span>‹‹</span><b>−10</b></div></div>
      <div class="skip side-forward" id="skipForward" hidden><div class="flash"><span>››</span><b>+10</b></div></div>
    </div>
    <p id="offline" hidden>Нет связи с компьютером</p>
    <h1 id="title">Lumiere</h1>
    <div id="dock">
      <div class="strip">
        <button type="button" class="play" id="play" aria-label="Воспроизвести"><svg viewBox="0 0 24 24" width="16" height="16" aria-hidden="true"><polygon points="9,5 19,12 9,19" fill="currentColor"></polygon></svg></button>
        <button type="button" id="prev" aria-label="Предыдущий"><svg viewBox="0 0 24 24" width="18" height="18" aria-hidden="true"><rect x="4" y="5" width="2.2" height="14" fill="currentColor"></rect><polygon points="19,5 9,12 19,19" fill="currentColor"></polygon></svg></button>
        <button type="button" id="back" aria-label="Назад на 10 секунд"><svg viewBox="0 0 24 24" width="22" height="22" aria-hidden="true"><path d="M12 5.5a6.5 6.5 0 1 1-5.8 3.5" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round"></path><polygon points="4.4,6.2 8.6,5.4 5.8,9.2" fill="currentColor"></polygon><text x="12" y="15.2" text-anchor="middle" font-size="7" font-family="-apple-system,sans-serif" fill="currentColor">10</text></svg></button>
        <button type="button" id="forward" aria-label="Вперёд на 10 секунд"><svg viewBox="0 0 24 24" width="22" height="22" aria-hidden="true"><path d="M12 5.5a6.5 6.5 0 1 0 5.8 3.5" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round"></path><polygon points="19.6,6.2 15.4,5.4 18.2,9.2" fill="currentColor"></polygon><text x="12" y="15.2" text-anchor="middle" font-size="7" font-family="-apple-system,sans-serif" fill="currentColor">10</text></svg></button>
        <button type="button" id="next" aria-label="Следующий"><svg viewBox="0 0 24 24" width="18" height="18" aria-hidden="true"><polygon points="5,5 15,12 5,19" fill="currentColor"></polygon><rect x="17.8" y="5" width="2.2" height="14" fill="currentColor"></rect></svg></button>
        <button type="button" class="rate" id="rate" aria-label="Скорость">1×</button>
        <span class="time" id="clock">0:00</span>
        <input id="bar" type="range" min="0" max="1" value="0" step="0.1" aria-label="Время">
        <span class="time" id="remain">−0:00</span>
        <button type="button" id="mute" aria-label="Громкость"><svg viewBox="0 0 24 24" width="18" height="18" aria-hidden="true"><polygon points="4,9 8,9 13,5 13,19 8,15 4,15" fill="currentColor"></polygon><path d="M16 9.2c1.1.9 1.1 4.7 0 5.6" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round"></path></svg></button>
        <button type="button" id="reload" aria-label="Обновить"><svg viewBox="0 0 24 24" width="18" height="18" aria-hidden="true"><path d="M18.5 12a6.5 6.5 0 1 1-1.7-4.4" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round"></path><polygon points="15.2,3.4 20.2,4.6 17.2,8.4" fill="currentColor"></polygon></svg></button>
        <button type="button" id="list" aria-label="Плейлист"><svg viewBox="0 0 24 24" width="18" height="18" aria-hidden="true"><rect x="4" y="6" width="16" height="1.8" rx=".4" fill="currentColor"></rect><rect x="4" y="11.1" width="16" height="1.8" rx=".4" fill="currentColor"></rect><rect x="4" y="16.2" width="16" height="1.8" rx=".4" fill="currentColor"></rect></svg></button>
      </div>
    </div>
    <div id="rates" hidden></div>
    <div id="volume" hidden><div id="volTrack" role="slider" aria-label="Громкость" aria-valuemin="0" aria-valuemax="100" aria-valuenow="100" tabindex="0"><i id="volGroove"><b id="volFill"></b></i></div></div>
    <div id="sheet" hidden>
      <div class="sheet">
        <div class="sheet-head">Плейлист <button type="button" id="sheetClose" aria-label="Закрыть">×</button></div>
        <div id="items"></div>
      </div>
    </div>
    <script>
    const key = new URLSearchParams(location.search).get('k') || '';
    const awake = document.getElementById('awake');
    const awakeSrc = 'data:video/mp4;base64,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bgAAAF0AAABwAAAAZgAAAFsAAAB1AAAAZAAAAGQAAABsAAAAXQAAAHAAAABtAAAAZgAAAG8AAABwAAAAXwAAAG4AAABhAAAAXgAAAHUAAABoAAAAaAAAAHUAAABhAAAAaQAAAHEAAABiAAAAcAAAAGkAAABfAAAAcAAAAGUAAABhAAAAbAAAAGQAAABsAAAAcAAAAF4AAABpAAAAdwAAAGEAAABxAAAAaQAAAF8AAAB3AAAAXwAAAGgAAABxAAAAYAAAAGoAAABxAAAAYwAAAHIAAAB2AAAAYQAAAHQAAABnAAAAbQAAAG0AAABjAAAAagAAAHgAAABeAAAAbwAAAHEAAABgAAAAdQAAAGwAAABgAAAAeAAAAGcAAABqAAAAeAAAAF0AAAByAAAAdgAAAF4AAAB3AAAAcQAAAF4AAABwAAAAaAAAAGYAAABxAAAAaQAAAGQAAAB1AAAAYQAAAGwAAAB0AAAAXgAAAG8AAABqAAAAYQAAAHEAAABnAAAAZwAAAHIAAABmAAAAaAAAAG0AAABiAAAAbAAAAHUAAABiAAAAbwAAAG0AAABeAAAAdgAAAG0AAABiAAAAdAAAAGYAAABuAAAAbwAAAFkAAABwAAAAaAAAAGEAAABpAAAAYAAAAGEAAABvAAAAVwAAAGcAAAB2AAAAVwAAAGcAAAB5AAAAWgAAAG0AAABlAAAAYwAAAGkAAABdAAAAYAAAAHAAAABaAAAAaQAAAGYAAABaAAAAcAAAAGUAAABcAAAAcQAAAGgAAABgAAAAdAAAAGUAAABtAAAAcgAAAFwAAAB1AAAAbQAAAFsAAABtAAAAagAAAF0AAABuAAAAZAAAAGAAAABrAAAAZAAAAGAAAAB0AAAAYgAAAGsAAABvAAAAWwAAAGkAAABkAAAAWAAAAHQAAABhAAAAaAAAAHAAAABkAAAAawAAAG0AAABbAAAAawAAAGoAAABaAAAAcAAAAGAAAABeAAAAcgAAAF4AAABkAAAAeQAAAFoAAABwAAAAbwAAAFkAAACAAAAAZwAAAGQAAAB0AAAAYQAAAGkAAAB8AAAAXgAAAGUAAABrAAAAYAAAAG8AAABqAAAAWQAAAGsAAABrAAAAZQAAAHYAAABfAAAAZQAAAG4AAABhAAAAbwAAAHAAAABbAAAAdAAAAGwAAABdAAAAfQAAAGIAAABhAAAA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';
    let movieReady = false;
    function holdMovie() {
      if (!movieReady) return;
      const pending = awake.play();
      if (pending && pending.catch) pending.catch(() => {});
    }
    fetch(awakeSrc).then((response) => response.blob()).then((blob) => {
      awake.src = URL.createObjectURL(blob);
      awake.volume = 1;
      awake.muted = false;
      movieReady = true;
    });

    const stage = document.getElementById('stage');
    const pic = document.getElementById('pic');
    const waiting = document.getElementById('waiting');
    const title = document.getElementById('title');
    const clock = document.getElementById('clock');
    const remain = document.getElementById('remain');
    const bar = document.getElementById('bar');
    const play = document.getElementById('play');
    const mute = document.getElementById('mute');
    const offline = document.getElementById('offline');
    const cue = document.getElementById('cue');
    const skipBack = document.getElementById('skipBack');
    const skipForward = document.getElementById('skipForward');
    const sheet = document.getElementById('sheet');
    const rates = document.getElementById('rates');
    const rateButton = document.getElementById('rate');
    const volumePanel = document.getElementById('volume');
    const volTrack = document.getElementById('volTrack');
    const volFill = document.getElementById('volFill');
    const viewport = document.querySelector('meta[name="viewport"]');
    const speeds = [0.5, 0.75, 1, 1.25, 1.5, 1.75, 2, 2.5, 3];
    const playSVG = '<svg viewBox="0 0 64 64" width="46" height="46" aria-hidden="true"><polygon points="24,14 52,32 24,50" fill="white"></polygon></svg>';
    const pauseSVG = '<svg viewBox="0 0 64 64" width="46" height="46" aria-hidden="true"><rect x="18" y="14" width="9" height="36" fill="white"></rect><rect x="37" y="14" width="9" height="36" fill="white"></rect></svg>';
    const iconPlay = '<svg viewBox="0 0 24 24" width="16" height="16" aria-hidden="true"><polygon points="9,5 19,12 9,19" fill="currentColor"></polygon></svg>';
    const iconPause = '<svg viewBox="0 0 24 24" width="16" height="16" aria-hidden="true"><rect x="6" y="5" width="4" height="14" rx="1" fill="currentColor"></rect><rect x="14" y="5" width="4" height="14" rx="1" fill="currentColor"></rect></svg>';
    const iconSpeaker = '<svg viewBox="0 0 24 24" width="18" height="18" aria-hidden="true"><polygon points="4,9 8,9 13,5 13,19 8,15 4,15" fill="currentColor"></polygon><path d="M16 9.2c1.1.9 1.1 4.7 0 5.6" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round"></path></svg>';
    const iconMuted = '<svg viewBox="0 0 24 24" width="18" height="18" aria-hidden="true"><polygon points="4,9 8,9 13,5 13,19 8,15 4,15" fill="currentColor"></polygon><path d="M16 8l5 8M21 8l-5 8" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round"></path></svg>';
    let duration = 0;
    let volume = 100;
    let muted = false;
    let playing = false;
    let touchingBar = false;
    let touchingVol = false;
    let volHold = 0;
    let playHold = 0;
    let rateValue = 1;
    let rateHold = 0;
    let misses = 0;
    let generation = 0;
    let shownSeq = 0;
    let pace = 0.07;
    let paced = false;
    let originSeq = 0;
    let originNow = 0;
    let listSig = '';
    let seenCue = null;
    let echoUntil = 0;
    const queue = [];

    function fmt(value) {
      let s = Math.max(0, Math.floor(value || 0));
      const h = Math.floor(s / 3600);
      const m = Math.floor((s % 3600) / 60);
      const sec = s % 60;
      const pad = (n) => String(n).padStart(2, '0');
      return h > 0 ? h + ':' + pad(m) + ':' + pad(sec) : m + ':' + pad(sec);
    }

    function paintPlay() {
      play.innerHTML = playing ? iconPause : iconPlay;
      play.setAttribute('aria-label', playing ? 'Пауза' : 'Воспроизвести');
    }

    function paintTimes(seconds) {
      clock.textContent = fmt(seconds);
      remain.textContent = '−' + fmt(Math.max(0, duration - seconds));
    }

    function formatRate(value) {
      const scaled = Math.round(value * 100);
      const whole = Math.floor(scaled / 100);
      const frac = scaled % 100;
      if (frac === 0) return whole + '×';
      if (frac % 10 === 0) return whole + ',' + (frac / 10) + '×';
      const text = String(frac);
      return whole + ',' + (text.length < 2 ? '0' + text : text) + '×';
    }

    function paintRate() {
      rateButton.textContent = formatRate(rateValue);
    }

    function paintRateMenu() {
      if (!rates.childElementCount) {
        speeds.forEach((value) => {
          const button = document.createElement('button');
          button.type = 'button';
          button.textContent = formatRate(value);
          button.onclick = () => chooseRate(value);
          rates.appendChild(button);
        });
      }
      Array.from(rates.children).forEach((button, index) => {
        button.className = Math.abs(speeds[index] - rateValue) < 0.01 ? 'on' : '';
      });
    }

    function chooseRate(value) {
      rateValue = value;
      rateHold = Date.now() + 500;
      paintRate();
      paintRateMenu();
      rates.hidden = true;
      cmd('rate', String(value));
    }

    function cmd(action, value) {
      let url = '/control?k=' + encodeURIComponent(key) + '&action=' + action;
      if (value !== undefined && value !== null) url += '&value=' + encodeURIComponent(value);
      fetch(url, { method: 'POST' });
    }

    function appendBytes(left, right) {
      if (!left.length) return right;
      const merged = new Uint8Array(left.length + right.length);
      merged.set(left, 0);
      merged.set(right, left.length);
      return merged;
    }

    function readPacket(buf) {
      if (buf.length < 20) return null;
      const view = new DataView(buf.buffer, buf.byteOffset, buf.byteLength);
      const len = view.getUint32(16);
      if (len < 100 || len > 2000000) return { error: true };
      if (buf.length < 20 + len) return null;
      return {
        seq: view.getUint32(0),
        gen: view.getUint32(4),
        at: view.getFloat64(8),
        jpeg: buf.slice(20, 20 + len),
        rest: buf.slice(20 + len)
      };
    }

    function dropQueue() {
      queue.forEach((frame) => frame.bitmap.close());
      queue.length = 0;
      shownSeq = 0;
      paced = false;
    }

    function pushFrame(seq, gen, at, bitmap) {
      const reset = gen !== generation;
      if (reset) {
        generation = gen;
        dropQueue();
      } else if (queue.length) {
        const delta = at - queue[queue.length - 1].at;
        if (delta > 0.025 && delta < 0.18) pace = pace * 0.85 + delta * 0.15;
      }
      queue.push({ seq: seq, at: at, bitmap: bitmap });
      const newest = at;
      while (queue.length > 1 && newest - queue[0].at > 2.8) {
        queue.shift().bitmap.close();
      }
      waiting.hidden = true;
      if (reset) retarget();
    }

    function draw(bitmap) {
      const changed = pic.width !== bitmap.width || pic.height !== bitmap.height;
      if (changed) {
        pic.width = bitmap.width;
        pic.height = bitmap.height;
        pic.dataset.ready = '1';
      }
      pic.getContext('2d').drawImage(bitmap, 0, 0);
      if (changed) fitStage();
    }

    function retarget() {
      paced = false;
    }

    function render(now) {
      requestAnimationFrame(render);
      if (!queue.length) return;
      const stepMs = Math.max(pace, 0.05) * 1000;
      if (!paced) {
        if (queue.length < 6) return;
        originSeq = queue[0].seq;
        originNow = now;
        paced = true;
      }
      if (now < originNow) return;
      let chosen = null;
      for (let i = 0; i < queue.length; i += 1) {
        if (queue[i].seq >= originSeq) {
          chosen = queue[i];
          break;
        }
      }
      if (!chosen) return;
      if (chosen.seq !== shownSeq) {
        draw(chosen.bitmap);
        shownSeq = chosen.seq;
      }
      originSeq = chosen.seq + 1;
      originNow = now + stepMs;
      const newest = queue[queue.length - 1].seq;
      if (newest - originSeq > 18) originSeq = newest - 6;
    }

    async function live() {
      let response;
      try {
        response = await fetch('/live?k=' + encodeURIComponent(key));
      } catch (error) {
        setTimeout(live, 500);
        return;
      }
      if (!response.ok || !response.body) {
        setTimeout(live, 500);
        return;
      }
      const reader = response.body.getReader();
      let buf = new Uint8Array(0);
      try {
        while (true) {
          const got = await reader.read();
          if (got.done) break;
          buf = appendBytes(buf, got.value);
          while (buf.length >= 20) {
            const frame = readPacket(buf);
            if (!frame) break;
            if (frame.error) throw new Error('bad');
            buf = frame.rest;
            incoming.push(frame);
            if (incoming.length > 12) incoming.splice(0, incoming.length - 8);
            decodeIncoming();
          }
        }
      } catch (error) {}
      setTimeout(live, 400);
    }

    const incoming = [];
    let decoding = false;
    function decodeIncoming() {
      if (decoding) return;
      decoding = true;
      const step = () => {
        const frame = incoming.shift();
        if (!frame) {
          decoding = false;
          return;
        }
        createImageBitmap(new Blob([frame.jpeg], { type: 'image/jpeg' })).then((bitmap) => {
          pushFrame(frame.seq, frame.gen, frame.at, bitmap);
          step();
        }).catch(() => step());
      };
      step();
    }

    function flash(kind) {
      cue.className = 'cue ' + kind;
      cue.innerHTML = kind === 'play' ? playSVG : pauseSVG;
      void cue.offsetWidth;
      cue.classList.add('run');
    }

    function setPlaying(next, announce) {
      playing = next;
      playHold = Date.now() + 450;
      paintPlay();
      if (announce) {
        flash(playing ? 'play' : 'pause');
        echoUntil = Date.now() + 800;
      }
    }

    function renderList(items, index) {
      const list = Array.isArray(items) ? items : [];
      const sig = String(index) + '|' + list.map((item) => item.i + ':' + item.t).join('|');
      if (sig === listSig) return;
      listSig = sig;
      const box = document.getElementById('items');
      box.replaceChildren();
      if (!list.length) {
        const empty = document.createElement('p');
        empty.className = 'empty';
        empty.textContent = 'В плейлисте пока пусто';
        box.appendChild(empty);
        return;
      }
      list.forEach((item) => {
        const row = document.createElement('button');
        row.type = 'button';
        if (item.i === index) row.className = 'on';
        row.textContent = item.t || 'Без названия';
        row.onclick = () => cmd('open', item.i);
        box.appendChild(row);
      });
    }

    function poll() {
      fetch('/status?k=' + encodeURIComponent(key))
        .then((response) => {
          if (!response.ok) throw new Error('no');
          return response.json();
        })
        .then((state) => {
          misses = 0;
          offline.hidden = true;
          title.textContent = state.title || 'Ничего не играет';
          if (Date.now() > playHold) {
            playing = !!state.playing;
            paintPlay();
          }
          duration = state.duration || 0;
          if (!touchingBar) {
            bar.max = Math.max(duration, 0.1);
            bar.value = state.time || 0;
            bar.disabled = duration <= 0;
            paintTimes(state.time || 0);
          }
          if (Date.now() > volHold && !touchingVol) {
            volume = state.volume || 0;
            muted = !!state.muted;
            paintVolume();
          }
          if (Date.now() > rateHold && typeof state.rate === 'number' && Math.abs(state.rate - rateValue) > 0.01) {
            rateValue = state.rate;
            paintRate();
            paintRateMenu();
          }
          renderList(state.items, state.index);
          if (typeof state.cue === 'number') {
            if (seenCue === null) {
              seenCue = state.cue;
              if (Date.now() < echoUntil) echoUntil = 0;
            } else if (state.cue !== seenCue) {
              seenCue = state.cue;
              if (Date.now() < echoUntil) {
                echoUntil = 0;
              } else if (state.cueKind === 'play' || state.cueKind === 'pause') {
                setPlaying(state.cueKind === 'play', false);
                flash(state.cueKind);
              }
            }
          }
        })
        .catch(() => {
          misses += 1;
          if (misses > 2) offline.hidden = false;
        })
        .finally(() => setTimeout(poll, 200));
    }

    document.getElementById('play').onclick = () => {
      setPlaying(!playing, true);
      cmd('toggle');
    };
    let chromeTimer = 0;
    let dismissClick = false;
    let sideTap = null;
    let skipSide = '';
    let skipTotal = 0;
    let skipUntil = 0;
    let skipTimer = 0;
    function hideChrome() {
      if (touchingBar || touchingVol || !sheet.hidden || !rates.hidden || !volumePanel.hidden) {
        chromeTimer = setTimeout(hideChrome, 3000);
        return;
      }
      document.body.classList.add('clean');
    }
    function showChrome() {
      document.body.classList.remove('clean');
      clearTimeout(chromeTimer);
      chromeTimer = setTimeout(hideChrome, 3000);
    }
    function singleTap() {
      if (document.body.classList.contains('clean')) {
        showChrome();
        return;
      }
      setPlaying(!playing, true);
      cmd('toggle');
      showChrome();
    }
    function seekBy(delta) {
      const current = Number(bar.value) || 0;
      let next = current + delta;
      if (next < 0) next = 0;
      if (duration > 0 && next > duration) next = duration;
      bar.value = next;
      paintTimes(next);
      cmd('skip', delta);
      const side = delta < 0 ? 'back' : 'forward';
      if (skipSide !== side || Date.now() > skipUntil) skipTotal = 0;
      skipSide = side;
      skipTotal += delta;
      skipUntil = Date.now() + 650;
      const node = side === 'back' ? skipBack : skipForward;
      const other = side === 'back' ? skipForward : skipBack;
      other.hidden = true;
      other.classList.remove('run');
      const label = (delta < 0 ? '−' : '+') + Math.abs(skipTotal);
      node.querySelector('b').textContent = label;
      node.hidden = false;
      node.classList.remove('run');
      void node.offsetWidth;
      node.classList.add('run');
      clearTimeout(skipTimer);
      skipTimer = setTimeout(() => {
        node.hidden = true;
        node.classList.remove('run');
      }, 650);
    }
    function zoneAt(event) {
      const box = stage.getBoundingClientRect();
      const x = event.clientX - box.left;
      if (x < box.width * 0.36) return 'back';
      if (x > box.width * 0.64) return 'forward';
      return 'middle';
    }
    stage.addEventListener('click', (event) => {
      if (dismissClick) {
        dismissClick = false;
        return;
      }
      if (event.target.closest && event.target.closest('button')) return;
      const zone = zoneAt(event);
      const now = Date.now();
      if (zone !== 'middle' && skipSide === zone && now < skipUntil) {
        if (sideTap) { clearTimeout(sideTap.timer); sideTap = null; }
        seekBy(zone === 'back' ? -10 : 10);
        return;
      }
      if (sideTap && sideTap.zone === zone && zone !== 'middle' && now - sideTap.at < 300) {
        clearTimeout(sideTap.timer);
        sideTap = null;
        seekBy(zone === 'back' ? -10 : 10);
        return;
      }
      if (sideTap) { clearTimeout(sideTap.timer); sideTap = null; }
      if (zone === 'middle') { singleTap(); return; }
      sideTap = { zone: zone, at: now, timer: setTimeout(() => { sideTap = null; singleTap(); }, 300) };
    });
    document.addEventListener('pointerdown', (event) => {
      holdMovie();
      const inRates = event.target.closest && event.target.closest('#rates, #rate');
      const inVolume = event.target.closest && event.target.closest('#volume, #mute');
      if ((!rates.hidden && !inRates) || (!volumePanel.hidden && !inVolume)) dismissClick = true;
      if (!rates.hidden && !inRates) rates.hidden = true;
      if (!volumePanel.hidden && !inVolume) volumePanel.hidden = true;
      if (document.body.classList.contains('clean')) return;
      if (event.target.closest && event.target.closest('#dock, button, input')) showChrome();
    }, true);
    document.getElementById('back').onclick = () => seekBy(-10);
    document.getElementById('forward').onclick = () => seekBy(10);
    document.getElementById('prev').onclick = () => cmd('prev');
    document.getElementById('next').onclick = () => cmd('next');
    rateButton.onclick = () => {
      volumePanel.hidden = true;
      rates.hidden = !rates.hidden;
      if (!rates.hidden) paintRateMenu();
      showChrome();
    };
    mute.onclick = () => {
      rates.hidden = true;
      volumePanel.hidden = !volumePanel.hidden;
      if (!volumePanel.hidden) placeVolume();
      showChrome();
    };
    function placeVolume() {
      const box = mute.getBoundingClientRect();
      const left = Math.max(8, Math.min(box.left + box.width / 2 - 22, window.innerWidth - 52));
      volumePanel.style.left = Math.round(left) + 'px';
      volumePanel.style.bottom = Math.round(window.innerHeight - box.top + 10) + 'px';
    }
    function paintVolume() {
      const shown = Math.max(0, Math.min(100, Math.round(volume)));
      volFill.style.height = shown + '%';
      volTrack.style.setProperty('--level', shown + '%');
      volTrack.setAttribute('aria-valuenow', String(shown));
      mute.innerHTML = (muted || shown <= 0) ? iconMuted : iconSpeaker;
    }
    function applyVolume(value) {
      const next = Math.max(0, Math.min(100, Math.round(value)));
      if (next === volume && !muted) {
        paintVolume();
        return;
      }
      volume = next;
      if (volume > 0) muted = false;
      volHold = Date.now() + 500;
      paintVolume();
      cmd('volume', String(volume));
    }
    function volumeFromY(clientY) {
      const box = volTrack.getBoundingClientRect();
      const ratio = 1 - (clientY - box.top) / Math.max(1, box.height);
      return Math.max(0, Math.min(100, Math.round(ratio * 100)));
    }
    volTrack.addEventListener('pointerdown', (event) => {
      touchingVol = true;
      volTrack.setPointerCapture(event.pointerId);
      applyVolume(volumeFromY(event.clientY));
      showChrome();
    });
    volTrack.addEventListener('pointermove', (event) => {
      if (!touchingVol) return;
      applyVolume(volumeFromY(event.clientY));
    });
    function endVolume() {
      if (!touchingVol) return;
      touchingVol = false;
      volHold = Date.now() + 500;
    }
    volTrack.addEventListener('pointerup', endVolume);
    volTrack.addEventListener('pointercancel', endVolume);
    document.querySelector('.strip').addEventListener('scroll', () => { volumePanel.hidden = true; });
    document.getElementById('reload').onclick = (event) => {
      event.preventDefault();
      const next = new URL(location.href);
      next.searchParams.delete('r');
      next.searchParams.set('r', String(Date.now()));
      location.replace(next.href);
    };
    document.getElementById('list').onclick = () => {
      volumePanel.hidden = true;
      rates.hidden = true;
      sheet.hidden = !sheet.hidden;
      showChrome();
    };
    document.getElementById('sheetClose').onclick = () => { sheet.hidden = true; };
    sheet.addEventListener('click', (event) => {
      if (event.target === sheet) sheet.hidden = true;
    });
    bar.addEventListener('pointerdown', () => { touchingBar = true; });
    bar.addEventListener('input', () => {
      paintTimes(Number(bar.value));
    });
    bar.addEventListener('change', () => {
      cmd('seek', bar.value);
      setTimeout(() => { touchingBar = false; }, 350);
    });

    function landscapeNow() {
      if (screen.orientation && String(screen.orientation.type || '').indexOf('landscape') === 0) return true;
      if (typeof window.orientation === 'number' && window.orientation !== 0) return Math.abs(window.orientation) === 90;
      return matchMedia('(orientation: landscape)').matches;
    }

    function fitStage() {
      const landscape = landscapeNow();
      let width = window.innerWidth;
      let height = window.innerHeight;
      if (window.visualViewport) {
        width = window.visualViewport.width;
        height = window.visualViewport.height;
      }
      const stale = landscape && width <= height + 1;
      if (stale) {
        width = Math.max(screen.width, screen.height);
        height = Math.min(screen.width, screen.height);
      }
      width = Math.max(1, Math.round(width));
      height = Math.max(1, Math.round(height));
      if (viewport && stale) {
        const content = 'width=' + width + ', initial-scale=1, minimum-scale=1, maximum-scale=1, viewport-fit=cover, user-scalable=no';
        if (viewport.getAttribute('content') !== content) viewport.setAttribute('content', content);
      }
      stage.style.paddingTop = landscape ? '0px' : '';
      stage.style.top = '0px';
      stage.style.left = '0px';
      stage.style.width = width + 'px';
      stage.style.height = height + 'px';
      const aspect = pic.dataset.ready === '1' && pic.width > 0 && pic.height > 0
        ? { w: pic.width, h: pic.height }
        : { w: 16, h: 9 };
      const boxW = Math.max(1, stage.clientWidth);
      const boxH = Math.max(1, stage.clientHeight);
      const scale = Math.min(boxW / aspect.w, boxH / aspect.h);
      pic.style.width = Math.max(1, Math.round(aspect.w * scale)) + 'px';
      pic.style.height = Math.max(1, Math.round(aspect.h * scale)) + 'px';
      if (!volumePanel.hidden) placeVolume();
      window.scrollTo(0, 0);
    }
    function scheduleFit() {
      fitStage();
      requestAnimationFrame(fitStage);
      setTimeout(fitStage, 60);
      setTimeout(fitStage, 300);
      setTimeout(fitStage, 800);
    }
    window.addEventListener('resize', fitStage);
    window.addEventListener('orientationchange', scheduleFit);
    window.addEventListener('pageshow', scheduleFit);
    if (window.visualViewport) {
      window.visualViewport.addEventListener('resize', fitStage);
      window.visualViewport.addEventListener('scroll', fitStage);
    }
    scheduleFit();

    if (!key) {
      title.textContent = 'Ссылка неполная';
      waiting.textContent = 'Отсканируйте код на компьютере ещё раз.';
    } else {
      requestAnimationFrame(render);
      showChrome();
      document.addEventListener('visibilitychange', () => {
        if (document.visibilityState === 'visible') holdMovie();
      });
      setInterval(holdMovie, 2000);
      live();
      poll();
    }
    </script>
    </body>
    </html>
    """
}
