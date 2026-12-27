import Foundation
import Network
import Security

struct ADBError: LocalizedError {
    let errorDescription: String?
    init(_ m: String) { errorDescription = m }
}

private let CNXN: UInt32 = 0x4e584e43, AUTH: UInt32 = 0x48545541, OPEN: UInt32 = 0x4e45504f
private let OKAY: UInt32 = 0x59414b4f, CLSE: UInt32 = 0x45534c43, WRTE: UInt32 = 0x45545257

/// Client ADB minimal (TCP 5555). Un seul appel à la fois.
final class ADB {
    private var conn: NWConnection?
    private var nextID: UInt32 = 1
    private var monkey: (local: UInt32, remote: UInt32)?

    func close() { conn?.cancel(); conn = nil; monkey = nil }

    func connect(host: String, onApproval: @escaping () -> Void) async throws {
        close()
        let c = NWConnection(host: NWEndpoint.Host(host), port: 5555, using: .tcp)
        conn = c
        let guardTask = watchdog(8)
        defer { guardTask.cancel() }
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            var done = false
            c.stateUpdateHandler = { state in
                if done { return }
                switch state {
                case .ready: done = true; k.resume()
                case .failed, .cancelled, .waiting:
                    done = true; k.resume(throwing: ADBError("Box injoignable"))
                default: break
                }
            }
            c.start(queue: DispatchQueue(label: "adb"))
        }
        let key = try privateKey()
        try await send(CNXN, 0x01000000, 4096, Data("host::\0".utf8))
        var signed = false
        var approval: Task<Void, Never>?
        defer { approval?.cancel() }
        while true {
            let m = try await read()
            if m.cmd == CNXN { return }
            guard m.cmd == AUTH, m.a0 == 1 else { continue }
            if !signed {
                signed = true
                guard let s = SecKeyCreateSignature(key, .rsaSignatureDigestPKCS1v15SHA1, m.data as CFData, nil)
                else { throw ADBError("Signature impossible") }
                try await send(AUTH, 2, 0, s as Data)
            } else {
                guardTask.cancel()
                approval = watchdog(60)
                onApproval()
                try await send(AUTH, 3, 0, try publicKey(key))
            }
        }
    }

    /// Lance monkey sur la box et garde le canal ouvert (envoi quasi immédiat).
    func startMonkey(fresh: Bool) async throws {
        let guardTask = watchdog(12)
        defer { guardTask.cancel() }
        let id = nextID
        nextID += 1
        // On réutilise le monkey déjà lancé : pas d'attente.
        let kill = fresh ? "pkill -f 'commands[.]monkey'; " : ""
        let cmd = "shell:pkill -x nc; " + kill + "pgrep -f 'commands[.]monkey' >/dev/null || { monkey --port 1080 >/dev/null 2>&1 & sleep 3; }; nc 127.0.0.1 1080\0"
        try await send(OPEN, id, 0, Data(cmd.utf8))
        while true {
            let m = try await read()
            guard m.a1 == id else { continue }
            if m.cmd == OKAY { monkey = (id, m.a0); break }
            if m.cmd == CLSE { throw ADBError("Monkey refusé") }
        }
        try await tell("getvar build.version.sdk", timeout: fresh ? 8 : 5)
    }

    func tell(_ line: String, timeout: UInt64 = 4) async throws {
        guard let s = monkey else { throw ADBError("Non connecté") }
        let guardTask = watchdog(timeout)
        defer { guardTask.cancel() }
        try await send(WRTE, s.local, s.remote, Data((line + "\n").utf8))
        var acked = false
        var reply = Data()
        while !acked || !reply.contains(10) {
            let m = try await read()
            guard m.a1 == s.local else { continue }
            if m.cmd == OKAY { acked = true }
            if m.cmd == WRTE {
                reply.append(m.data)
                try await send(OKAY, s.local, s.remote, Data())
            }
            if m.cmd == CLSE { throw ADBError("Canal fermé") }
        }
        if !reply.starts(with: Data("OK".utf8)) { throw ADBError("Commande refusée") }
    }

    func shell(_ command: String) async throws {
        let guardTask = watchdog(10)
        defer { guardTask.cancel() }
        let id = nextID
        nextID += 1
        try await send(OPEN, id, 0, Data("shell:\(command)\0".utf8))
        while true {
            let m = try await read()
            guard m.a1 == id else { continue }
            if m.cmd == WRTE { try await send(OKAY, id, m.a0, Data()) }
            if m.cmd == CLSE {
                if m.a0 != 0 { try await send(CLSE, id, m.a0, Data()) }
                return
            }
        }
    }

    private func watchdog(_ seconds: UInt64) -> Task<Void, Never> {
        let c = conn
        return Task {
            try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
            if !Task.isCancelled { c?.cancel() }
        }
    }

    private func send(_ cmd: UInt32, _ a0: UInt32, _ a1: UInt32, _ data: Data) async throws {
        guard let c = conn else { throw ADBError("Non connecté") }
        let sum = data.reduce(UInt32(0)) { $0 &+ UInt32($1) }
        var packet = Data()
        for v in [cmd, a0, a1, UInt32(data.count), sum, cmd ^ 0xffffffff] {
            withUnsafeBytes(of: v.littleEndian) { packet.append(contentsOf: $0) }
        }
        packet.append(data)
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            c.send(content: packet, completion: .contentProcessed { e in
                if let e { k.resume(throwing: e) } else { k.resume() }
            })
        }
    }

    private func receive(_ n: Int) async throws -> Data {
        if n == 0 { return Data() }
        guard let c = conn else { throw ADBError("Non connecté") }
        return try await withCheckedThrowingContinuation { k in
            c.receive(minimumIncompleteLength: n, maximumLength: n) { d, _, _, e in
                if let d, d.count == n { k.resume(returning: d) }
                else { k.resume(throwing: e ?? ADBError("Connexion coupée")) }
            }
        }
    }

    private func read() async throws -> (cmd: UInt32, a0: UInt32, a1: UInt32, data: Data) {
        let h = [UInt8](try await receive(24))
        func word(_ i: Int) -> UInt32 { (0..<4).reduce(0) { $0 | UInt32(h[i * 4 + $1]) << (8 * $1) } }
        let length = Int(word(3))
        guard length <= 1 << 20 else { throw ADBError("Réponse invalide") }
        return (word(0), word(1), word(2), try await receive(length))
    }

    // Clé RSA créée sur l'iPhone et gardée dans le trousseau.
    private func privateKey() throws -> SecKey {
        let tag = Data("fr.maison.adbkey".utf8)
        let query: [CFString: Any] = [kSecClass: kSecClassKey, kSecAttrApplicationTag: tag,
                                      kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecReturnRef: true]
        var item: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess { return item as! SecKey }
        let params: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048,
            kSecPrivateKeyAttrs: [kSecAttrIsPermanent: true, kSecAttrApplicationTag: tag] as [CFString: Any]]
        guard let k = SecKeyCreateRandomKey(params as CFDictionary, nil) else { throw ADBError("Clé impossible") }
        return k
    }

    // Format de clé publique attendu par Android.
    private func publicKey(_ key: SecKey) throws -> Data {
        guard let pub = SecKeyCopyPublicKey(key),
              let der = SecKeyCopyExternalRepresentation(pub, nil) as Data?, der.count >= 265
        else { throw ADBError("Clé illisible") }
        let bytes = [UInt8](der)[9..<265].reversed()
        let le = [UInt8](bytes)
        var n = (0..<64).map { i in (0..<4).reduce(UInt32(0)) { $0 | UInt32(le[i * 4 + $1]) << (8 * $1) } }
        var inv = n[0]
        for _ in 0..<5 { inv = inv &* (2 &- n[0] &* inv) }
        var out = Data()
        func put(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { out.append(contentsOf: $0) } }
        put(64)
        put(0 &- inv)
        n.forEach(put)
        n.append(0)
        var r = [UInt32](repeating: 0, count: 65)
        r[0] = 1
        for _ in 0..<4096 {
            var carry: UInt32 = 0
            for i in 0..<65 { let next = r[i] >> 31; r[i] = r[i] << 1 | carry; carry = next }
            var i = 64
            while i > 0 && r[i] == n[i] { i -= 1 }
            if r[i] >= n[i] {
                var borrow = false
                for j in 0..<65 {
                    let (a, o1) = r[j].subtractingReportingOverflow(n[j])
                    let (b, o2) = a.subtractingReportingOverflow(borrow ? 1 : 0)
                    r[j] = b
                    borrow = o1 || o2
                }
            }
        }
        r.prefix(64).forEach(put)
        put(65537)
        return Data((out.base64EncodedString() + " iphone@telecommande\0").utf8)
    }
}
