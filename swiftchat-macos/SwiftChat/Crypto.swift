import Foundation
import CryptoKit

/// 端到端加密：X25519 密钥交换 + AES-256-GCM，与 Rust 版完全兼容。
/// keys.json 格式：{"secret":b64,"public":b64,"peers":{id:pub_b64}}
enum Crypto {
    struct Keys: Codable {
        var secret: String = ""
        var publicKey: String = ""
        var peers: [String: String] = [:]
        var account_id: String?
        var verified: [String: String]?

        enum CodingKeys: String, CodingKey {
            case secret
            case publicKey = "public"
            case peers, verified, account_id
        }
    }

    private static let lock = NSRecursiveLock()

    private static var keysURL: URL { Storage.file("keys.json") }

    static func loadKeys() -> Keys {
        lock.lock(); defer { lock.unlock() }
        var k = Keys()
        if let d = try? Data(contentsOf: keysURL),
           let v = try? JSONDecoder().decode(Keys.self, from: d) {
            k = v
        }
        if k.secret.isEmpty || k.publicKey.isEmpty {
            let priv = Curve25519.KeyAgreement.PrivateKey()
            k.secret = priv.rawRepresentation.base64EncodedString()
            k.publicKey = priv.publicKey.rawRepresentation.base64EncodedString()
            save(k)
        }
        return k
    }

    private static func save(_ k: Keys) {
        Storage.writePretty(keysURL, k)
    }

    static func myPublic() -> String {
        loadKeys().publicKey
    }

    private static var activePattern = ""
    private static var observations: [String: String] = [:]

    static func setPattern(_ pattern: String) {
        lock.lock(); defer { lock.unlock() }
        activePattern = pattern
    }

    static func pattern() -> String {
        lock.lock(); defer { lock.unlock() }
        return activePattern
    }

    static func patternTag() -> String {
        let value = pattern()
        return value.isEmpty ? "" : digest("SwiftChat-discovery-v2:" + value)
    }

    static func known(_ id: String) -> Bool {
        Storage.loadSettings().peers.contains { $0.id == id && $0.trusted }
    }

    static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func fingerprint(_ id: String) -> String {
        let keys = loadKeys()
        return id.isEmpty ? digest(keys.publicKey) : keys.peers[id].map(digest) ?? ""
    }

    static func observe(_ id: String, fingerprint: String) {
        lock.lock(); defer { lock.unlock() }
        if fingerprint.isEmpty {
            observations[id] = "legacy"
        } else if let pinned = loadKeys().verified?[id], pinned != fingerprint {
            observations[id] = "changed"
        } else if observations[id] == "legacy" {
            observations.removeValue(forKey: id)
        }
    }

    static func status(_ id: String) -> String {
        let friend = known(id)
        lock.lock(); defer { lock.unlock() }
        if let state = observations[id] { return state }
        guard friend else { return "new" }
        let keys = loadKeys()
        guard let key = keys.peers[id], keys.verified?[id] == digest(key) else { return "pending" }
        return "verified"
    }

    static func peerKey(_ id: String) -> String? {
        let friend = known(id)
        lock.lock(); defer { lock.unlock() }
        let keys = loadKeys()
        guard friend, observations[id] == nil,
              let key = keys.peers[id], keys.verified?[id] == digest(key) else { return nil }
        return key
    }

    static func pin(_ id: String, _ key: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        var keys = loadKeys()
        keys.peers[id] = key
        if keys.verified == nil { keys.verified = [:] }
        keys.verified?[id] = digest(key)
        do {
            try JSONEncoder().encode(keys).write(to: keysURL, options: .atomic)
            observations.removeValue(forKey: id)
            return true
        } catch {
            return false
        }
    }

    static func hasKey(_ peerId: String) -> Bool {
        peerKey(peerId) != nil
    }

    private static func sharedKey(_ peerId: String) -> SymmetricKey? {
        let k = loadKeys()
        guard let peerPubB64 = peerKey(peerId),
              let secRaw = Data(base64Encoded: k.secret),
              let pubRaw = Data(base64Encoded: peerPubB64),
              secRaw.count == 32, pubRaw.count == 32,
              let priv = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: secRaw),
              let pub = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: pubRaw),
              let shared = try? priv.sharedSecretFromKeyAgreement(with: pub) else { return nil }
        let data = shared.withUnsafeBytes { Data($0) }
        return SymmetricKey(data: data)
    }

    /// 加密：返回 (base64 密文含 16 字节 tag, base64 nonce)。
    static func encrypt(_ peerId: String, _ plaintext: String) -> (String, String)? {
        guard let key = sharedKey(peerId) else { return nil }
        return seal(key: key, plaintext: plaintext)
    }

    static func decrypt(_ peerId: String, _ cipherB64: String, _ nonceB64: String) -> String? {
        guard let key = sharedKey(peerId) else { return nil }
        return open(key: key, cipherB64: cipherB64, nonceB64: nonceB64)
    }

    static func encryptWithKey(_ keyB64: String, _ plaintext: String) -> (String, String)? {
        guard let kd = Data(base64Encoded: keyB64), kd.count == 32 else { return nil }
        return seal(key: SymmetricKey(data: kd), plaintext: plaintext)
    }

    static func decryptWithKey(_ keyB64: String, _ cipherB64: String, _ nonceB64: String) -> String? {
        guard let kd = Data(base64Encoded: keyB64), kd.count == 32 else { return nil }
        return open(key: SymmetricKey(data: kd), cipherB64: cipherB64, nonceB64: nonceB64)
    }

    private static func seal(key: SymmetricKey, plaintext: String) -> (String, String)? {
        guard let sealed = try? AES.GCM.seal(Data(plaintext.utf8), using: key) else { return nil }
        let nonceData = sealed.nonce.withUnsafeBytes { Data($0) }
        // Rust aes-gcm 的密文 = 密文本体 + 16 字节 tag
        var ct = Data(sealed.ciphertext)
        ct.append(sealed.tag)
        return (ct.base64EncodedString(), nonceData.base64EncodedString())
    }

    private static func open(key: SymmetricKey, cipherB64: String, nonceB64: String) -> String? {
        guard let ctWithTag = Data(base64Encoded: cipherB64),
              let nb = Data(base64Encoded: nonceB64), nb.count == 12,
              ctWithTag.count >= 16 else { return nil }
        let ct = ctWithTag.subdata(in: 0..<(ctWithTag.count - 16))
        let tag = ctWithTag.subdata(in: (ctWithTag.count - 16)..<ctWithTag.count)
        guard let nonce = try? AES.GCM.Nonce(data: nb),
              let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: ct, tag: tag),
              let pt = try? AES.GCM.open(box, using: key) else { return nil }
        return String(data: pt, encoding: .utf8)
    }
}
