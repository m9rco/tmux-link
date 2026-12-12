import CryptoKit
import Foundation
import Security

enum Identity {
  private static let cacheLock = NSLock()
  private static var cachedKey: Curve25519.Signing.PrivateKey?

  static func clearCache() {
    cacheLock.lock()
    cachedKey = nil
    cacheLock.unlock()
  }

  static func load() throws -> Curve25519.Signing.PrivateKey {
    cacheLock.lock()
    if let cached = cachedKey {
      cacheLock.unlock()
      return cached
    }
    cacheLock.unlock()
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: "dev.tmuxlink.identity", kSecAttrAccount as String: "ssh-ed25519",
    ]
    var item: CFTypeRef?
    var lookup = query
    lookup[kSecReturnData as String] = true
    let status = SecItemCopyMatching(lookup as CFDictionary, &item)
    if status == errSecSuccess, let data = item as? Data {
      let key = try Curve25519.Signing.PrivateKey(rawRepresentation: data)
      cacheLock.lock()
      cachedKey = key
      cacheLock.unlock()
      return key
    }
    guard status == errSecItemNotFound else {
      throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
    }
    let key = Curve25519.Signing.PrivateKey()
    var record = query
    record[kSecValueData as String] = key.rawRepresentation
    record[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    let saved = SecItemAdd(record as CFDictionary, nil)
    guard saved == errSecSuccess else {
      throw NSError(domain: NSOSStatusErrorDomain, code: Int(saved))
    }
    cacheLock.lock()
    cachedKey = key
    cacheLock.unlock()
    return key
  }

  static func publicLine() throws -> String {
    var wire = Data()
    for part in [Data("ssh-ed25519".utf8), try load().publicKey.rawRepresentation] {
      var size = UInt32(part.count).bigEndian
      wire.append(Data(bytes: &size, count: 4))
      wire.append(part)
    }
    return "ssh-ed25519 " + wire.base64EncodedString() + " tmux-link-ios"
  }
}
