import Foundation
import CryptoKit
import Security
import UIKit

// Pair-once link with the SiteScan PC app.
// 1. The PC shows a QR code: http://<ip>:47813/pair/<id>#<secret P>. P only lives in the QR code.
// 2. This phone makes its own random key K and sends it to the PC sealed with P (AES-256-GCM).
// 3. Both screens show the same four words made from P and K. You compare them, then approve on the PC.
// 4. K is kept in the iPhone Keychain. Every later send is sealed with K, with this phone's id and the time
//    covered by the encryption tag, so a copied or old message is refused by the PC.

enum PairingWords {
    // The same 64 words are in the PC app (pairing.go). Do not change one list without the other.
    static let list: [String] = [
        "amber", "apple", "arrow", "atlas", "beach", "berry", "bison", "cabin",
        "cedar", "cloud", "comet", "coral", "daisy", "delta", "eagle", "ember",
        "fable", "fern", "field", "flame", "forest", "gecko", "glade", "grape",
        "harbor", "hazel", "heron", "honey", "iris", "ivory", "jade", "kayak",
        "lemon", "lilac", "lotus", "maple", "marsh", "meadow", "mint", "moon",
        "nova", "ocean", "olive", "onyx", "orchid", "otter", "panda", "pearl",
        "pine", "plum", "quartz", "raven", "reef", "river", "robin", "sage",
        "sand", "silver", "spark", "stone", "tiger", "tulip", "violet", "willow"
    ]

    static func words(secret: Data, key: Data) -> String {
        var input = Data("SiteScan words v1|".utf8)
        input.append(secret)
        input.append(key)
        let h = Array(SHA256.hash(data: input))
        return (0..<4).map { list[Int(h[$0] & 63)] }.joined(separator: " ")
    }
}

enum Keychain {
    private static let service = "com.aanan.sitescan"

    private static func base(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    @discardableResult
    static func set(_ data: Data, account: String) -> Bool {
        SecItemDelete(base(account) as CFDictionary)
        var add = base(account)
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    static func get(account: String) -> Data? {
        var query = base(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess else { return nil }
        return out as? Data
    }

    static func delete(account: String) {
        SecItemDelete(base(account) as CFDictionary)
    }
}

func randomHex(_ bytes: Int) -> String {
    var b = [UInt8](repeating: 0, count: bytes)
    _ = SecRandomCopyBytes(kSecRandomDefault, bytes, &b)
    return b.map { String(format: "%02x", $0) }.joined()
}

enum DeviceIdentity {
    static var id: String {
        let key = "sitescan.deviceid"
        if let v = UserDefaults.standard.string(forKey: key), v.count == 32 { return v }
        let v = randomHex(16)
        UserDefaults.standard.set(v, forKey: key)
        return v
    }
    static var name: String { UIDevice.current.name }
}

struct PairedPC: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var host: String
    var port: Int
    var added: Date
    var lastSent: Date?
}

/// The list of paired PCs. The secret keys are not in this list; they are in the Keychain.
final class PCStore: ObservableObject {
    static let shared = PCStore()
    @Published private(set) var pcs: [PairedPC] = []
    private let defaultsKey = "sitescan.pcs"

    private init() {
        guard let d = UserDefaults.standard.data(forKey: defaultsKey),
              let list = try? JSONDecoder().decode([PairedPC].self, from: d) else { return }
        pcs = list.filter { Keychain.get(account: "pc." + $0.id) != nil }
    }

    private func persist() {
        if let d = try? JSONEncoder().encode(pcs) { UserDefaults.standard.set(d, forKey: defaultsKey) }
    }

    func add(_ pc: PairedPC, key: Data) -> Bool {
        guard Keychain.set(key, account: "pc." + pc.id) else { return false }
        pcs.append(pc)
        persist()
        return true
    }

    func remove(_ pc: PairedPC) {
        Keychain.delete(account: "pc." + pc.id)
        pcs.removeAll { $0.id == pc.id }
        persist()
    }

    func markSent(_ id: String) {
        guard let i = pcs.firstIndex(where: { $0.id == id }) else { return }
        pcs[i].lastSent = Date()
        persist()
    }

    func key(for pc: PairedPC) -> SymmetricKey? {
        guard let d = Keychain.get(account: "pc." + pc.id), d.count == 32 else { return nil }
        return SymmetricKey(data: d)
    }
}

struct PairCode {
    let host: String
    let port: Int
    let sid: String
    let secret: Data

    static func parse(_ text: String) -> PairCode? {
        guard let comps = URLComponents(string: text), comps.scheme == "http",
              let host = comps.host, let port = comps.port, port > 0, port < 65536,
              PairingCode.isLocal(host),
              let fragment = comps.fragment, let secret = PairingCode.base64URL(fragment), secret.count == 32
        else { return nil }
        let parts = comps.path.split(separator: "/").map(String.init)
        guard parts.count == 2, parts[0] == "pair", parts[1].count == 32,
              parts[1].allSatisfy({ $0.isHexDigit }) else { return nil }
        return PairCode(host: host, port: port, sid: parts[1], secret: secret)
    }
}

enum Pairer {
    /// Runs the pairing. `onWords` is called as soon as the four check words are known.
    static func join(_ code: PairCode, onWords: @escaping (String) -> Void) async throws -> PairedPC {
        var keyBytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, 32, &keyBytes) == errSecSuccess else {
            throw SendError.failed("Could not make a key on this iPhone.")
        }
        let k = Data(keyBytes)
        let words = PairingWords.words(secret: code.secret, key: k)
        await MainActor.run { onWords(words) }

        let payload: [String: String] = ["ID": DeviceIdentity.id, "Name": DeviceIdentity.name,
                                         "Key": k.base64EncodedString()]
        let plain = try JSONSerialization.data(withJSONObject: payload)
        let pk = SymmetricKey(data: code.secret)
        guard let sealed = try AES.GCM.seal(plain, using: pk, authenticating: Data("SS1-pair".utf8)).combined,
              let url = URL(string: "http://\(code.host):\(code.port)/pair/\(code.sid)/join") else {
            throw SendError.failed("Could not prepare the pairing message.")
        }
        var request = URLRequest(url: url, timeoutInterval: 150)
        request.httpMethod = "POST"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")

        let data: Data
        do {
            let (d, response) = try await URLSession.shared.upload(for: request, from: sealed)
            guard let http = response as? HTTPURLResponse else { throw SendError.failed("No answer from the PC.") }
            if http.statusCode != 200 {
                let text = String(data: d, encoding: .utf8) ?? "The PC refused."
                throw SendError.failed(text.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            data = d
        } catch let e as SendError {
            throw e
        } catch {
            throw SendError.failed("Could not reach the PC. Use the same Wi-Fi, keep SiteScan open on the PC, and allow Local Network for SiteScan in Settings.")
        }

        guard let box = try? AES.GCM.SealedBox(combined: data),
              let out = try? AES.GCM.open(box, using: pk, authenticating: Data("SS1-pair-ok".utf8)),
              let obj = try? JSONSerialization.jsonObject(with: out) as? [String: String],
              obj["ok"] == "1" else {
            throw SendError.failed("The answer from the PC could not be checked. Try pairing again.")
        }
        let pc = PairedPC(id: randomHex(16), name: obj["pc"] ?? "PC", host: code.host, port: code.port,
                          added: Date(), lastSent: nil)
        let stored = await MainActor.run { PCStore.shared.add(pc, key: k) }
        guard stored else { throw SendError.failed("Could not keep the key safely on this iPhone.") }
        return pc
    }
}

enum PCUploader {
    static func send(file: URL, to pc: PairedPC) async throws {
        guard let key = await MainActor.run(body: { PCStore.shared.key(for: pc) }) else {
            throw SendError.failed("The key for this PC is missing. Remove it and pair again.")
        }
        let device = DeviceIdentity.id
        let ts = String(Int(Date().timeIntervalSince1970))
        let body: Data = try await Task.detached(priority: .userInitiated) {
            let plain = try Data(contentsOf: file, options: .mappedIfSafe)
            if plain.count > 190_000_000 { throw SendError.tooBig }
            let aad = Data("SS1|\(device)|\(ts)".utf8)
            guard let sealed = try AES.GCM.seal(plain, using: key, authenticating: aad).combined else {
                throw SendError.failed("Could not encrypt the scan.")
            }
            return sealed
        }.value
        guard let url = URL(string: "http://\(pc.host):\(pc.port)/recv") else {
            throw SendError.failed("The address of this PC is not valid. Pair again.")
        }
        var request = URLRequest(url: url, timeoutInterval: 300)
        request.httpMethod = "POST"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue(device, forHTTPHeaderField: "X-SS-Device")
        request.setValue(ts, forHTTPHeaderField: "X-SS-Time")
        do {
            let (data, response) = try await URLSession.shared.upload(for: request, from: body)
            guard let http = response as? HTTPURLResponse else { throw SendError.failed("No answer from the PC.") }
            if http.statusCode != 200 {
                let text = String(data: data, encoding: .utf8) ?? "The PC refused the scan."
                throw SendError.failed(text.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        } catch let e as SendError {
            throw e
        } catch {
            throw SendError.failed("Could not reach \(pc.name). Keep SiteScan open on the PC, use the same Wi-Fi, and allow Local Network for SiteScan in Settings. If the PC's address changed, remove it in My PCs and pair again.")
        }
    }
}
