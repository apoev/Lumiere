import AppKit
import CoreImage
import Darwin
import Foundation
import ImageIO
import SystemConfiguration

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
    private static let keyName = "lumiere.broadcastKey"

    /// Один и тот же ключ между запусками, чтобы ссылку на телефоне можно было сохранить.
    static var token: String {
        if let saved = UserDefaults.standard.string(forKey: keyName), saved.count >= 16 {
            return saved
        }
        let fresh = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        UserDefaults.standard.set(fresh, forKey: keyName)
        return fresh
    }
}

private final class BroadcastServer {
    let token = BroadcastLink.token
    private(set) var port: UInt16 = 0

    private let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("lumiere-broadcast", isDirectory: true)
    private let queue = DispatchQueue(label: "lumiere.broadcast.http")
    private let clients = DispatchQueue(label: "lumiere.broadcast.clients", attributes: .concurrent)
    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var source: DispatchSourceRead?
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
        guard port > 0, let host = Self.shareHost() else { return nil }
        return URL(string: "http://\(host):\(port)/watch?k=\(token)")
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
        query["k"] == token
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

    /// Имя компьютера в сети не меняется, когда роутер выдаёт новый IP.
    private static func shareHost() -> String? {
        if let raw = SCDynamicStoreCopyLocalHostName(nil) as String? {
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty {
                return name + ".local"
            }
        }
        return lanHost()
    }

    private static func lanHost() -> String? {
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let first = pointer else { return nil }
        defer { freeifaddrs(first) }
        var wifi: String?
        var other: String?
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
            let name = String(cString: item.pointee.ifa_name)
            if name == "en0" {
                wifi = ip
            } else if other == nil, name.hasPrefix("en") {
                other = ip
            }
        }
        return wifi ?? other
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
            lead = "Наведите камеру один раз или сохраните ссылку на телефоне. Она не меняется. Звук остаётся на компьютере, на экране телефона только картинка и кнопки."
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
    .stage canvas { display: block; max-width: 100%; max-height: 100%; background: #000; }
    .wait { position: absolute; inset: 0; display: flex; align-items: center; justify-content: center; color: var(--muted); font-size: 14px; pointer-events: none; }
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
      holdScreen();
      const inRates = event.target.closest && event.target.closest('#rates, #rate');
      const inVolume = event.target.closest && event.target.closest('#volume, #mute');
      if ((!rates.hidden && !inRates) || (!volumePanel.hidden && !inVolume)) dismissClick = true;
      if (!rates.hidden && !inRates) rates.hidden = true;
      if (!volumePanel.hidden && !inVolume) volumePanel.hidden = true;
      if (document.body.classList.contains('clean')) return;
      if (event.target.closest && event.target.closest('#dock, button, input')) showChrome();
    }, true);
    document.addEventListener('visibilitychange', () => {
      if (document.visibilityState === 'visible') holdScreen();
    });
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

    const awakeSrc = 'data:video/mp4;base64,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';
    let awake = null;
    let awakeStarted = false;
    let awakeReady = null;
    function holdScreen() {
      if (document.visibilityState === 'hidden') return;
      if (navigator.wakeLock) navigator.wakeLock.request('screen').catch(() => {});
      if (!awakeReady) {
        awakeReady = fetch(awakeSrc).then((response) => response.blob()).then((blob) => {
          awake = document.createElement('video');
          awake.setAttribute('playsinline', '');
          awake.setAttribute('webkit-playsinline', '');
          awake.disableRemotePlayback = true;
          awake.loop = true;
          awake.volume = 0;
          awake.src = URL.createObjectURL(new Blob([blob], { type: 'video/mp4' }));
          awake.style.cssText = 'position:fixed;left:0;bottom:0;width:2px;height:2px;opacity:.02;pointer-events:none';
          awake.addEventListener('playing', () => { awakeStarted = true; });
          awake.addEventListener('pause', () => {
            if (awakeStarted && document.visibilityState === 'visible') awake.play().catch(() => {});
          });
          document.body.appendChild(awake);
        }).catch(() => { awakeReady = null; });
      }
      awakeReady.then(() => {
        if (awake && awake.paused && document.visibilityState === 'visible') awake.play().catch(() => {});
      });
    }

    if (!key) {
      title.textContent = 'Ссылка неполная';
      waiting.textContent = 'Отсканируйте код на компьютере ещё раз.';
    } else {
      requestAnimationFrame(render);
      showChrome();
      holdScreen();
      live();
      poll();
    }
    </script>
    </body>
    </html>
    """
}
