import CryptoKit
import Darwin
import Foundation
import Network
import Security

extension Notification.Name {
  static let tmuxLinkNetworkPathChanged = Notification.Name("dev.tmuxlink.networkPathChanged")
}

/// Bridges Rust's SSH byte stream onto Apple's native `URLSessionWebSocketTask` (CFNetwork).
///
/// Using Apple's native TLS/HTTP stack preserves iOS system proxy/PAC support, Wi-Fi Assist,
/// Happy Eyeballs, and Safari/CFNetwork TLS compatibility on corporate Wi-Fi networks that
/// blackhole raw `rustls` sockets, while preserving full mTLS client-certificate enforcement
/// and end-to-end SSH host-key pinning inside Rust (`russh`).
enum NativeWebSocketBridge {
  private static let cacheLock = NSLock()
  private static var credentialCache: [Data: URLCredential] = [:]
  private static let pool = NativeWebSocketSessionPool()
  private static let pathWatcher = NetworkPathWatcher { satisfied, interfaceChanged in
    if interfaceChanged || satisfied {
      pool.retireAll()
    }
    DispatchQueue.main.async {
      NotificationCenter.default.post(
        name: .tmuxLinkNetworkPathChanged,
        object: nil,
        userInfo: [
          "satisfied": satisfied,
          "interfaceChanged": interfaceChanged,
        ]
      )
    }
  }

  static func register() {
    tl_set_ws_connector(nativeWebSocketConnect)
    pathWatcher.start()
  }

  /// Non-destructively retires pooled URLSessions so subsequent dials create fresh
  /// TLS handshakes without interrupting unrelated live WebSockets.
  static func retireConnections() {
    pool.retireAll()
  }

  static func clearCache() {
    cacheLock.lock()
    credentialCache.removeAll()
    cacheLock.unlock()
    pool.reset()
  }

  /// Transient CFNetwork TLS / network-handover handshake failures that often clear
  /// immediately on a fresh ephemeral `URLSession` (avoiding stale TLS 1.3 session
  /// tickets or dead interface sockets after Wi-Fi <-> 4G/5G switches).
  static func shouldRetryWithFreshSession(_ error: Error) -> Bool {
    let nsError = error as NSError
    guard nsError.domain == NSURLErrorDomain else { return false }
    switch URLError.Code(rawValue: nsError.code) {
    case .secureConnectionFailed,
         .networkConnectionLost,
         .cannotConnectToHost,
         .cannotFindHost,
         .dnsLookupFailed:
      return true
    default:
      return false
    }
  }

  /// Materializes a Keychain-backed `URLCredential` (`SecIdentity`) from DER client cert + PKCS#8 P-256 key.
  /// Required because iOS `URLSession` mTLS challenges only accept a Keychain `SecIdentity`.
  static func urlCredential(certDER: Data, keyPKCS8: Data) throws -> URLCredential {
    let cacheKey = Data(SHA256.hash(data: certDER + keyPKCS8))
    cacheLock.lock()
    if let cached = credentialCache[cacheKey] {
      cacheLock.unlock()
      return cached
    }
    cacheLock.unlock()

    guard let cert = SecCertificateCreateWithData(nil, certDER as CFData) else {
      throw RelayError("无效的 mTLS 客户端证书")
    }

    if let existing = findIdentity(matchingCertDER: certDER) {
      let cred = URLCredential(identity: existing, certificates: [cert], persistence: .forSession)
      storeCachedCredential(cred, for: cacheKey)
      return cred
    }

    let p256Key: P256.Signing.PrivateKey
    do {
      p256Key = try P256.Signing.PrivateKey(derRepresentation: keyPKCS8)
    } catch {
      throw RelayError("无效的 mTLS P-256 私钥")
    }

    let keyAttrs: [String: Any] = [
      kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
      kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
      kSecAttrKeySizeInBits as String: 256,
    ]
    var cfErr: Unmanaged<CFError>?
    guard let secKey = SecKeyCreateWithData(p256Key.x963Representation as CFData, keyAttrs as CFDictionary, &cfErr) else {
      let desc = cfErr?.takeRetainedValue().localizedDescription ?? "SecKeyCreateWithData failed"
      throw RelayError("无法载入客户端私钥：\(desc)")
    }

    let certHashHex = SHA256.hash(data: certDER).map { String(format: "%02x", $0) }.joined()
    let keyTag = Data("dev.tmuxlink.urlsession.mtls.key.\(certHashHex)".utf8)
    let certLabel = "dev.tmuxlink.urlsession.mtls.cert.\(certHashHex)"

    let addKeyQuery: [String: Any] = [
      kSecClass as String: kSecClassKey,
      kSecValueRef as String: secKey,
      kSecAttrApplicationTag as String: keyTag,
      kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
    ]
    let keyStatus = SecItemAdd(addKeyQuery as CFDictionary, nil)
    guard keyStatus == errSecSuccess || keyStatus == errSecDuplicateItem else {
      throw RelayError("无法将客户端私钥存入钥匙串（\(keyStatus)）")
    }

    let addCertQuery: [String: Any] = [
      kSecClass as String: kSecClassCertificate,
      kSecValueRef as String: cert,
      kSecAttrLabel as String: certLabel,
      kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
    ]
    let certStatus = SecItemAdd(addCertQuery as CFDictionary, nil)
    guard certStatus == errSecSuccess || certStatus == errSecDuplicateItem else {
      throw RelayError("无法将客户端证书存入钥匙串（\(certStatus)）")
    }

    if let identity = findIdentity(matchingCertDER: certDER) {
      let cred = URLCredential(identity: identity, certificates: [cert], persistence: .forSession)
      storeCachedCredential(cred, for: cacheKey)
      return cred
    }

    // If iOS Keychain did not auto-link the imported key by public-key hash, read the
    // certificate's exact kSecAttrPublicKeyHash and re-store the key with matching kSecAttrApplicationLabel.
    var certAttrsRef: CFTypeRef?
    let certAttrsQuery: [String: Any] = [
      kSecClass as String: kSecClassCertificate,
      kSecAttrLabel as String: certLabel,
      kSecReturnAttributes as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    if SecItemCopyMatching(certAttrsQuery as CFDictionary, &certAttrsRef) == errSecSuccess,
       let attrs = certAttrsRef as? [String: Any],
       let pubKeyHash = attrs[kSecAttrPublicKeyHash as String] as? Data
    {
      SecItemDelete([
        kSecClass as String: kSecClassKey,
        kSecAttrApplicationTag as String: keyTag,
      ] as CFDictionary)
      var relinkedKeyQuery = addKeyQuery
      relinkedKeyQuery[kSecAttrApplicationLabel as String] = pubKeyHash
      _ = SecItemAdd(relinkedKeyQuery as CFDictionary, nil)
    }

    guard let identity = findIdentity(matchingCertDER: certDER) else {
      throw RelayError("钥匙串中未能匹配客户端证书与私钥")
    }
    let cred = URLCredential(identity: identity, certificates: [cert], persistence: .forSession)
    storeCachedCredential(cred, for: cacheKey)
    return cred
  }

  private static func storeCachedCredential(_ cred: URLCredential, for key: Data) {
    cacheLock.lock()
    credentialCache[key] = cred
    cacheLock.unlock()
  }

  private static func findIdentity(matchingCertDER certDER: Data) -> SecIdentity? {
    let query: [String: Any] = [
      kSecClass as String: kSecClassIdentity,
      kSecReturnRef as String: true,
      kSecMatchLimit as String: kSecMatchLimitAll,
    ]
    var items: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &items) == errSecSuccess,
          let identities = items as? [SecIdentity]
    else {
      return nil
    }
    for identity in identities {
      var secCert: SecCertificate?
      if SecIdentityCopyCertificate(identity, &secCert) == errSecSuccess,
         let secCert,
         (SecCertificateCopyData(secCert) as Data) == certDER
      {
        return identity
      }
    }
    return nil
  }

  fileprivate static func open(
    urlString: String,
    certDER: Data?,
    keyPKCS8: Data?,
    cancelFd: Int32
  ) throws -> Int32 {
    let watcher = CancelWatcher(fd: cancelFd)
    defer { watcher.stop() }

    guard let url = URL(string: urlString), url.scheme?.lowercased() == "wss", url.host != nil else {
      throw RelayError("无效的 WSS 地址")
    }
    let credential: URLCredential?
    let credentialKey: Data
    if let certDER, let keyPKCS8, !certDER.isEmpty, !keyPKCS8.isEmpty {
      credential = try urlCredential(certDER: certDER, keyPKCS8: keyPKCS8)
      credentialKey = Data(SHA256.hash(data: certDER + keyPKCS8))
    } else {
      credential = nil
      credentialKey = Data()
    }

    if watcher.isCancelled {
      throw RelayError("request cancelled")
    }

    // Attempt 1: fast path using pooled ephemeral URLSession (reuses TLS 1.3 cache).
    let firstPump = NativeWebSocketPump(pool: pool, url: url, credential: credential, credentialKey: credentialKey)
    switch firstPump.connectAndBridge(watcher: watcher) {
    case .success(let fd):
      return fd
    case .failure(let firstError):
      guard firstError.retryFreshSession, !watcher.isCancelled else {
        throw RelayError(firstError.message)
      }
      // Evict the stale URLSession (non-destructively for any unrelated live sockets)
      // and immediately retry once with a clean TLS handshake on the active interface.
      pool.retireSession(for: credentialKey)
      let freshPump = NativeWebSocketPump(pool: pool, url: url, credential: credential, credentialKey: credentialKey)
      switch freshPump.connectAndBridge(watcher: watcher) {
      case .success(let fd):
        return fd
      case .failure(let retryError):
        if retryError.retryFreshSession {
          pool.retireSession(for: credentialKey)
        }
        throw RelayError(retryError.message)
      }
    }
  }
}

/// Watches the Rust-provided `cancel_fd` across one or more dial attempts and owns closing it.
private final class CancelWatcher {
  private let lock = NSLock()
  private var cancelled = false
  private var closed = false
  private var activeCancelHandler: (() -> Void)?
  private var source: DispatchSourceRead?
  private let fd: Int32

  init(fd: Int32) {
    self.fd = fd
    guard fd >= 0 else { return }
    var pfd = pollfd(fd: fd, events: Int16(POLLIN | POLLHUP | POLLERR), revents: 0)
    if Darwin.poll(&pfd, 1, 0) > 0 {
      cancelled = true
      closed = true
      Darwin.close(fd)
      return
    }
    let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue.global(qos: .userInitiated))
    src.setEventHandler { [weak self] in
      self?.triggerCancel()
    }
    src.setCancelHandler {
      Darwin.close(fd)
    }
    source = src
    src.resume()
  }

  var isCancelled: Bool {
    lock.lock()
    let value = cancelled
    lock.unlock()
    return value
  }

  func setActiveHandler(_ handler: (() -> Void)?) -> Bool {
    lock.lock()
    if cancelled {
      lock.unlock()
      return false
    }
    activeCancelHandler = handler
    lock.unlock()
    return true
  }

  private func triggerCancel() {
    lock.lock()
    if cancelled {
      lock.unlock()
      return
    }
    cancelled = true
    let handler = activeCancelHandler
    activeCancelHandler = nil
    lock.unlock()
    handler?()
  }

  func stop() {
    lock.lock()
    activeCancelHandler = nil
    let src = source
    source = nil
    let shouldCloseRaw = !closed && src == nil && fd >= 0
    closed = true
    lock.unlock()
    src?.cancel()
    if shouldCloseRaw {
      Darwin.close(fd)
    }
  }
}

/// Monitors iOS network interface transitions (Wi-Fi <-> 4G/5G, offline <-> online)
/// so stale TLS sessions are retired immediately and disconnected terminals reconnect at 0ms.
private final class NetworkPathWatcher {
  private let lock = NSLock()
  private let queue = DispatchQueue(label: "dev.tmuxlink.network-path", qos: .utility)
  private var monitor: NWPathMonitor?
  private var lastSignature: String?
  private var lastInterfaces: String?
  private let onChange: (Bool, Bool) -> Void

  init(onChange: @escaping (Bool, Bool) -> Void) {
    self.onChange = onChange
  }

  func start() {
    lock.lock()
    guard monitor == nil else {
      lock.unlock()
      return
    }
    let mon = NWPathMonitor()
    mon.pathUpdateHandler = { [weak self] path in
      self?.handle(path)
    }
    monitor = mon
    lock.unlock()
    mon.start(queue: queue)
  }

  private func handle(_ path: NWPath) {
    let satisfied = path.status == .satisfied
    let activeInterfaces = path.availableInterfaces
      .filter { path.usesInterfaceType($0.type) }
      .map { "\($0.name):\(Self.typeLabel($0.type))" }
      .sorted()
      .joined(separator: ",")
    let signature = "\(satisfied ? "up" : "down")|\(activeInterfaces)"

    lock.lock()
    let previousSignature = lastSignature
    let previousInterfaces = lastInterfaces
    lastSignature = signature
    lastInterfaces = activeInterfaces
    lock.unlock()

    // Ignore the initial baseline path emission at launch.
    guard let previousSignature, previousSignature != signature else { return }
    let interfaceChanged = satisfied && previousInterfaces != activeInterfaces
    onChange(satisfied, interfaceChanged)
  }

  private static func typeLabel(_ type: NWInterface.InterfaceType) -> String {
    switch type {
    case .wifi: return "wifi"
    case .cellular: return "cell"
    case .wiredEthernet: return "eth"
    case .loopback: return "lo"
    default: return "other"
    }
  }
}

private struct PumpOpenError: Error {
  let message: String
  let retryFreshSession: Bool
}

/// Shared ephemeral `URLSession` pool keyed by mTLS credential identity so
/// consecutive WebSocket connections reuse CFNetwork's in-memory TLS 1.3 session
/// cache without persisting anything to disk or mixing client certificates.
private final class NativeWebSocketSessionPool: NSObject, URLSessionDelegate, URLSessionTaskDelegate, URLSessionWebSocketDelegate {
  private let lock = NSLock()
  private var sessions: [Data: URLSession] = [:]
  private var sessionCredentials: [ObjectIdentifier: URLCredential] = [:]
  private var pumps: [ObjectIdentifier: NativeWebSocketPump] = [:]

  private func ensureSessionLocked(for credentialKey: Data, credential: URLCredential?) -> URLSession {
    if let existing = sessions[credentialKey] { return existing }
    let config = URLSessionConfiguration.ephemeral
    config.waitsForConnectivity = false
    config.urlCredentialStorage = nil
    config.urlCache = nil
    config.httpCookieStorage = nil
    config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
    config.timeoutIntervalForRequest = 15
    // Never cap timeoutIntervalForResource to a short value on a long-lived terminal WebSocket.
    config.timeoutIntervalForResource = 60 * 60 * 24 * 7
    config.allowsCellularAccess = true
    config.allowsExpensiveNetworkAccess = true
    config.allowsConstrainedNetworkAccess = true
    let created = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    sessions[credentialKey] = created
    if let credential {
      sessionCredentials[ObjectIdentifier(created)] = credential
    }
    return created
  }

  func makeTask(url: URL, credentialKey: Data, credential: URLCredential?, pump: NativeWebSocketPump) -> URLSessionWebSocketTask {
    lock.lock()
    let activeSession = ensureSessionLocked(for: credentialKey, credential: credential)
    let task = activeSession.webSocketTask(with: url)
    task.maximumMessageSize = 1024 * 1024
    pumps[ObjectIdentifier(task)] = pump
    lock.unlock()
    return task
  }

  func unregister(task: URLSessionTask) {
    lock.lock()
    pumps.removeValue(forKey: ObjectIdentifier(task))
    lock.unlock()
  }

  /// Retires one credential's pooled `URLSession` cleanly without killing unrelated live tasks.
  func retireSession(for credentialKey: Data) {
    lock.lock()
    let old = sessions.removeValue(forKey: credentialKey)
    lock.unlock()
    old?.finishTasksAndInvalidate()
  }

  /// Retires all pooled `URLSession`s cleanly (used on Wi-Fi <-> 4G/5G path changes).
  func retireAll() {
    lock.lock()
    let oldSessions = Array(sessions.values)
    sessions.removeAll()
    lock.unlock()
    for session in oldSessions {
      session.finishTasksAndInvalidate()
    }
  }

  func reset() {
    lock.lock()
    let oldSessions = Array(sessions.values)
    sessions.removeAll()
    sessionCredentials.removeAll()
    let active = Array(pumps.values)
    pumps.removeAll()
    lock.unlock()
    for session in oldSessions {
      session.invalidateAndCancel()
    }
    for pump in active {
      pump.handlePoolReset()
    }
  }

  private func pump(for task: URLSessionTask) -> NativeWebSocketPump? {
    lock.lock()
    let found = pumps[ObjectIdentifier(task)]
    lock.unlock()
    return found
  }

  private func credential(for session: URLSession) -> URLCredential? {
    lock.lock()
    let found = sessionCredentials[ObjectIdentifier(session)]
    lock.unlock()
    return found
  }

  func urlSession(
    _ session: URLSession,
    didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodClientCertificate,
       let credential = credential(for: session)
    {
      completionHandler(.useCredential, credential)
      return
    }
    completionHandler(.performDefaultHandling, nil)
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodClientCertificate,
       let credential = pump(for: task)?.credential ?? credential(for: session)
    {
      completionHandler(.useCredential, credential)
      return
    }
    completionHandler(.performDefaultHandling, nil)
  }

  func urlSession(
    _ session: URLSession,
    webSocketTask: URLSessionWebSocketTask,
    didOpenWithProtocol protocolName: String?
  ) {
    pump(for: webSocketTask)?.handleOpen()
  }

  func urlSession(
    _ session: URLSession,
    webSocketTask: URLSessionWebSocketTask,
    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
    reason: Data?
  ) {
    pump(for: webSocketTask)?.handleClose(code: closeCode)
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    didCompleteWithError error: Error?
  ) {
    pump(for: task)?.handleComplete(error: error)
    unregister(task: task)
  }

  func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
    lock.lock()
    sessionCredentials.removeValue(forKey: ObjectIdentifier(session))
    lock.unlock()
  }
}

private final class NativeWebSocketPump {
  private unowned let pool: NativeWebSocketSessionPool
  let url: URL
  let credential: URLCredential?
  private let credentialKey: Data

  private let stateLock = NSLock()
  private var openFinished = false
  private var openError: PumpOpenError?
  private var closed = false

  private let sendCondition = NSCondition()
  private var inFlightSends = 0
  private static let maxInFlightSends = 4

  private let openSemaphore = DispatchSemaphore(value: 0)
  private let rxQueue = DispatchQueue(label: "dev.tmuxlink.native-ws-rx", qos: .userInitiated)
  private let txQueue = DispatchQueue(label: "dev.tmuxlink.native-ws-tx", qos: .userInitiated)
  private let pumpGroup = DispatchGroup()

  private var task: URLSessionWebSocketTask!
  private var pingTimer: DispatchSourceTimer?
  private var localFd: Int32 = -1

  init(pool: NativeWebSocketSessionPool, url: URL, credential: URLCredential?, credentialKey: Data) {
    self.pool = pool
    self.url = url
    self.credential = credential
    self.credentialKey = credentialKey
  }

  func connectAndBridge(watcher: CancelWatcher) -> Result<Int32, PumpOpenError> {
    let armed = watcher.setActiveHandler { [weak self] in
      self?.finishOpen(error: PumpOpenError(message: "request cancelled", retryFreshSession: false))
      self?.tearDown()
    }
    guard armed else {
      return .failure(PumpOpenError(message: "request cancelled", retryFreshSession: false))
    }
    defer { _ = watcher.setActiveHandler(nil) }

    let wsTask = pool.makeTask(url: url, credentialKey: credentialKey, credential: credential, pump: self)
    stateLock.lock()
    task = wsTask
    let alreadyClosed = closed
    stateLock.unlock()

    if alreadyClosed {
      tearDown()
      return .failure(PumpOpenError(message: "request cancelled", retryFreshSession: false))
    }

    wsTask.resume()

    if openSemaphore.wait(timeout: .now() + .seconds(12)) == .timedOut {
      finishOpen(error: PumpOpenError(message: "连接超时", retryFreshSession: false))
      tearDown()
      return .failure(PumpOpenError(message: "连接超时", retryFreshSession: false))
    }

    stateLock.lock()
    let err = openError
    stateLock.unlock()

    if let err {
      tearDown()
      return .failure(err)
    }

    var pair: [Int32] = [-1, -1]
    guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
      tearDown()
      return .failure(PumpOpenError(message: "本地连接失败", retryFreshSession: false))
    }

    var one: Int32 = 1
    setsockopt(pair[0], SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    setsockopt(pair[1], SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    var bufSize: Int32 = 131_072
    setsockopt(pair[0], SOL_SOCKET, SO_SNDBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
    setsockopt(pair[0], SOL_SOCKET, SO_RCVBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))

    localFd = pair[0]
    let rustFd = pair[1]

    // Keep localFd alive until both upload and download pumps exit.
    pumpGroup.enter()
    pumpGroup.enter()
    pumpGroup.notify(queue: DispatchQueue.global(qos: .utility)) { [self] in
      if localFd >= 0 {
        Darwin.close(localFd)
        localFd = -1
      }
    }

    startKeepalive()
    startUploadPump()
    startDownloadPump()
    return .success(rustFd)
  }

  func handleOpen() {
    finishOpen(error: nil)
  }

  func handleClose(code: URLSessionWebSocketTask.CloseCode) {
    finishOpen(error: PumpOpenError(message: "WebSocket closed (\(code.rawValue))", retryFreshSession: false))
    tearDown()
  }

  func handleComplete(error: Error?) {
    if let error {
      let retryFresh = NativeWebSocketBridge.shouldRetryWithFreshSession(error)
      finishOpen(error: PumpOpenError(message: error.localizedDescription, retryFreshSession: retryFresh))
    } else {
      finishOpen(error: PumpOpenError(message: "WebSocket closed", retryFreshSession: false))
    }
    tearDown()
  }

  func handlePoolReset() {
    finishOpen(error: PumpOpenError(message: "WebSocket session reset", retryFreshSession: false))
    tearDown()
  }

  private func finishOpen(error: PumpOpenError?) {
    stateLock.lock()
    if openFinished {
      stateLock.unlock()
      return
    }
    openFinished = true
    openError = error
    stateLock.unlock()
    openSemaphore.signal()
  }

  private func isClosed() -> Bool {
    stateLock.lock()
    let value = closed
    stateLock.unlock()
    return value
  }

  private func tearDown() {
    stateLock.lock()
    if closed {
      stateLock.unlock()
      return
    }
    closed = true
    let timer = pingTimer
    pingTimer = nil
    let fd = localFd
    let activeTask = task
    stateLock.unlock()

    timer?.cancel()
    if fd >= 0 {
      _ = Darwin.shutdown(fd, SHUT_RDWR)
    }
    if let activeTask {
      activeTask.cancel(with: .normalClosure, reason: nil)
      pool.unregister(task: activeTask)
    }
    sendCondition.lock()
    sendCondition.broadcast()
    sendCondition.unlock()
  }

  private func startKeepalive() {
    // End-to-end SSH pings run every 5s and the relay pings every 20s; keep a
    // gentle client WS ping as a secondary dead-socket guard without racing
    // brief cellular stalls.
    let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
    timer.schedule(deadline: .now() + .seconds(35), repeating: .seconds(35))
    timer.setEventHandler { [weak self] in
      guard let self, !self.isClosed() else { return }
      let watchdog = DispatchWorkItem { [weak self] in
        self?.tearDown()
      }
      DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .seconds(15), execute: watchdog)
      self.task.sendPing { [weak self] error in
        watchdog.cancel()
        if error != nil {
          self?.tearDown()
        }
      }
    }
    stateLock.lock()
    if closed {
      stateLock.unlock()
      timer.cancel()
      return
    }
    pingTimer = timer
    stateLock.unlock()
    timer.resume()
  }

  private func startUploadPump() {
    txQueue.async { [self] in
      defer {
        tearDown()
        pumpGroup.leave()
      }
      var buffer = [UInt8](repeating: 0, count: 16_384)
      while !isClosed() {
        let count = buffer.withUnsafeMutableBytes { raw -> Int in
          guard let base = raw.baseAddress else { return -1 }
          while true {
            let n = Darwin.read(localFd, base, raw.count)
            if n < 0 && errno == EINTR { continue }
            return n
          }
        }
        if count <= 0 { break }
        // Pipeline up to 4 outbound binary frames with NSCondition backpressure.
        let deadline = Date().addingTimeInterval(20)
        sendCondition.lock()
        while !isClosed() && inFlightSends >= Self.maxInFlightSends {
          if !sendCondition.wait(until: deadline) { break }
        }
        if isClosed() || inFlightSends >= Self.maxInFlightSends {
          sendCondition.unlock()
          break
        }
        inFlightSends += 1
        sendCondition.unlock()

        let chunk = Data(bytes: buffer, count: count)
        task.send(.data(chunk)) { [weak self] error in
          guard let self else { return }
          self.sendCondition.lock()
          self.inFlightSends = max(0, self.inFlightSends - 1)
          self.sendCondition.signal()
          self.sendCondition.unlock()
          if error != nil {
            self.tearDown()
          }
        }
      }
    }
  }

  private func startDownloadPump() {
    receiveNext()
  }

  private func receiveNext() {
    guard !isClosed() else {
      pumpGroup.leave()
      return
    }
    task.receive { [self] result in
      rxQueue.async { [self] in
        guard !isClosed() else {
          pumpGroup.leave()
          return
        }
        switch result {
        case .success(.data(let data)):
          if !writeAll(data) {
            tearDown()
            pumpGroup.leave()
            return
          }
          receiveNext()
        case .success(.string):
          tearDown()
          pumpGroup.leave()
        case .success:
          tearDown()
          pumpGroup.leave()
        case .failure:
          tearDown()
          pumpGroup.leave()
        }
      }
    }
  }

  private func writeAll(_ data: Data) -> Bool {
    guard !data.isEmpty else { return true }
    return data.withUnsafeBytes { raw -> Bool in
      guard let base = raw.baseAddress else { return true }
      var offset = 0
      while offset < raw.count {
        let n = Darwin.write(localFd, base.advanced(by: offset), raw.count - offset)
        if n < 0 && errno == EINTR { continue }
        if n <= 0 { return false }
        offset += n
      }
      return true
    }
  }
}

private func writeErrorBuffer(_ message: String, to errBuf: UnsafeMutablePointer<CChar>?, length: Int) {
  guard let errBuf, length > 0 else { return }
  let utf8 = Array(message.utf8.prefix(length - 1))
  for i in 0..<utf8.count {
    errBuf[i] = CChar(bitPattern: utf8[i])
  }
  errBuf[utf8.count] = 0
}

private func nativeWebSocketConnect(
  urlPtr: UnsafePointer<CChar>?,
  certPtr: UnsafePointer<UInt8>?,
  certLen: Int,
  keyPtr: UnsafePointer<UInt8>?,
  keyLen: Int,
  cancelFd: Int32,
  errBuf: UnsafeMutablePointer<CChar>?,
  errBufLen: Int
) -> Int32 {
  guard let urlPtr else {
    if cancelFd >= 0 { Darwin.close(cancelFd) }
    writeErrorBuffer("missing WebSocket URL", to: errBuf, length: errBufLen)
    return -1
  }
  let urlString = String(cString: urlPtr)
  let certDER: Data? = (certPtr != nil && certLen > 0) ? Data(bytes: certPtr!, count: certLen) : nil
  let keyPKCS8: Data? = (keyPtr != nil && keyLen > 0) ? Data(bytes: keyPtr!, count: keyLen) : nil
  do {
    return try NativeWebSocketBridge.open(
      urlString: urlString,
      certDER: certDER,
      keyPKCS8: keyPKCS8,
      cancelFd: cancelFd
    )
  } catch {
    writeErrorBuffer(error.localizedDescription, to: errBuf, length: errBufLen)
    return -1
  }
}
