import Darwin
import Foundation

/// Публикует lumiere.local в локальной сети, пока включена трансляция.
/// Имя одно на все компьютеры: его держит тот, на котором трансляция сейчас включена.
final class BroadcastSharedName {
    private let host: String
    private let ip: String
    private let interfaceIndex: UInt32
    private let queue = DispatchQueue(label: "lumiere.broadcast.name")
    private var service: OpaquePointer?
    private var source: DispatchSourceRead?
    private let api = MDNS.shared

    init(host: String, ip: String, interfaceIndex: UInt32) {
        self.host = host
        self.ip = ip
        self.interfaceIndex = interfaceIndex
    }

    func start() -> Bool {
        var reader: DispatchSourceRead?
        let ready: Bool = queue.sync {
            guard let api else { return false }
            var connection: OpaquePointer?
            guard api.create(&connection) == 0, let connection else { return false }
            var record: OpaquePointer?
            var address = in_addr()
            guard ip.withCString({ inet_pton(AF_INET, $0, &address) }) == 1 else {
                api.deallocate(connection)
                return false
            }
            let fullName = host.hasSuffix(".") ? host : host + "."
            let flags = MDNS.unique | MDNS.forceMulticast
            let status = fullName.withCString { name in
                withUnsafeBytes(of: address) { raw -> Int32 in
                    guard let bytes = raw.baseAddress else { return -1 }
                    return api.register(
                        connection,
                        &record,
                        flags,
                        interfaceIndex,
                        name,
                        MDNS.typeA,
                        MDNS.classIN,
                        UInt16(raw.count),
                        bytes,
                        120,
                        { _, _, _, _, _ in },
                        nil
                    )
                }
            }
            guard status == 0 else {
                api.deallocate(connection)
                return false
            }
            let fd = api.socket(connection)
            guard fd >= 0 else {
                api.deallocate(connection)
                return false
            }
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in
                guard let self, let service = self.service, let api = self.api else { return }
                _ = api.process(service)
            }
            service = connection
            self.source = source
            reader = source
            return true
        }
        reader?.resume()
        return ready
    }

    func stop() {
        let done = DispatchSemaphore(value: 0)
        queue.async { [self] in
            let api = self.api
            let connection = service
            service = nil
            guard let reader = source else {
                if let connection, let api { api.deallocate(connection) }
                done.signal()
                return
            }
            source = nil
            reader.setCancelHandler {
                if let connection, let api { api.deallocate(connection) }
                done.signal()
            }
            reader.cancel()
        }
        done.wait()
    }
}

private enum MDNS {
    static let unique: UInt32 = 0x20
    static let forceMulticast: UInt32 = 0x400
    static let typeA: UInt16 = 1
    static let classIN: UInt16 = 1

    typealias Reply = @convention(c) (
        OpaquePointer?,
        OpaquePointer?,
        UInt32,
        Int32,
        UnsafeMutableRawPointer?
    ) -> Void
    typealias Create = @convention(c) (UnsafeMutablePointer<OpaquePointer?>) -> Int32
    typealias Register = @convention(c) (
        OpaquePointer,
        UnsafeMutablePointer<OpaquePointer?>,
        UInt32,
        UInt32,
        UnsafePointer<CChar>,
        UInt16,
        UInt16,
        UInt16,
        UnsafeRawPointer,
        UInt32,
        Reply?,
        UnsafeMutableRawPointer?
    ) -> Int32
    typealias Socket = @convention(c) (OpaquePointer) -> Int32
    typealias Process = @convention(c) (OpaquePointer) -> Int32
    typealias Deallocate = @convention(c) (OpaquePointer) -> Void

    struct API {
        var create: Create
        var register: Register
        var socket: Socket
        var process: Process
        var deallocate: Deallocate
    }

    static let shared: API? = {
        let names = ["/usr/lib/system/libsystem_dnssd.dylib", "libsystem_dnssd.dylib"]
        var library: UnsafeMutableRawPointer?
        for name in names {
            library = dlopen(name, RTLD_LAZY)
            if library != nil { break }
        }
        guard let library else { return nil }
        func symbol<T>(_ name: String) -> T? {
            guard let pointer = dlsym(library, name) else { return nil }
            return unsafeBitCast(pointer, to: T.self)
        }
        guard
            let create: Create = symbol("DNSServiceCreateConnection"),
            let register: Register = symbol("DNSServiceRegisterRecord"),
            let socket: Socket = symbol("DNSServiceRefSockFD"),
            let process: Process = symbol("DNSServiceProcessResult"),
            let deallocate: Deallocate = symbol("DNSServiceRefDeallocate")
        else { return nil }
        return API(create: create, register: register, socket: socket, process: process, deallocate: deallocate)
    }()
}
