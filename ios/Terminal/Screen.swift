import Darwin
import Foundation
import SafariServices
import SwiftUI
import UIKit
import WebKit

// FitAddon requests whole rows and columns. Stretch just the remaining fraction
// of a cell over the grid; UIKit maps touches through the same transform.
private final class TerminalViewport: UIView {
  let web: WKWebView
  private var measuredArea = CGSize.zero
  private var grid = CGSize.zero
  private var cursor: (row: Int, rows: Int)?
  private var offset: CGFloat = 0
  private var previousTravel: CGFloat = 0

  init(web: WKWebView) {
    self.web = web
    super.init(frame: .zero)
    clipsToBounds = true
    web.layer.anchorPoint = .zero
    addSubview(web)
  }

  required init?(coder: NSCoder) { fatalError() }

  func setCursor(row: Int, rows: Int) {
    cursor = (0..<rows).contains(row) ? (row, rows) : nil
    positionCanvas()
  }

  func setMeasurement(area: CGSize, grid: CGSize) {
    guard measuredArea != area || self.grid != grid else { return }
    measuredArea = area
    self.grid = grid
    setNeedsLayout()
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard bounds.width > 0, bounds.height > 0 else { return }
    // The keyboard clips this viewport. Only a change to the session's full
    // bounds (such as rotation) should change the web page or send a PTY resize.
    let fullHeight = superview.map { convert($0.bounds, from: $0).maxY } ?? bounds.height
    let canvas = CGSize(width: bounds.width, height: max(fullHeight, bounds.height))
    UIView.performWithoutAnimation {
      if web.bounds.size != canvas { web.bounds = CGRect(origin: .zero, size: canvas) }
      if grid.width > 0, grid.height > 0,
         abs(measuredArea.width - canvas.width) < 1, abs(measuredArea.height - canvas.height) < 1 {
        web.transform = CGAffineTransform(scaleX: canvas.width / grid.width, y: canvas.height / grid.height)
      }
      positionCanvas()
    }
  }

  private func positionCanvas() {
    let height = web.bounds.height
    let travel = max(0, height - bounds.height)
    // TUI composers draw their border, extra input lines and footer below the
    // caret. Show the bottom of the grid on open, including for a software caret.
    if offset == previousTravel { offset = travel }
    if travel > 0, let cursor {
      let rowHeight = height / CGFloat(cursor.rows)
      let top = CGFloat(cursor.row) * rowHeight
      if top < offset {
        offset = max(0, top - 2 * rowHeight)
      } else if top + rowHeight > offset + bounds.height {
        // Return to the bottom when it fits with the caret. In a short window
        // center an intermediate caret until the bottom becomes reachable.
        offset = top >= travel ? travel : top + (rowHeight - bounds.height) / 2
      }
    }
    offset = min(travel, max(0, offset))
    previousTravel = travel
    UIView.performWithoutAnimation {
      web.layer.position = CGPoint(x: bounds.minX, y: bounds.minY - offset)
    }
  }

  func relativeGridPoint(_ point: CGPoint) -> CGPoint {
    let local = web.convert(point, from: self)
    return CGPoint(x: local.x / max(1, grid.width), y: local.y / max(1, grid.height))
  }
}

// Coalesce burst terminal output while WebKit is busy rendering, keeping
// idle keystroke echo at zero extra delay and preserving bounded backpressure.
final class TerminalDisplayPump: @unchecked Sendable {
  let maxBufferedBytes: Int
  private let condition = NSCondition()
  private var pending = Data()
  private var inFlight = false
  private var paused = false
  private var cancelled = false

  init(maxBufferedBytes: Int = 262_144) {
    self.maxBufferedBytes = maxBufferedBytes
  }

  func enqueue(_ payload: Data) -> Data? {
    guard !payload.isEmpty else { return nil }
    condition.lock()
    defer { condition.unlock() }
    while !cancelled && !pending.isEmpty && (paused || pending.count + payload.count > maxBufferedBytes) {
      condition.wait()
    }
    guard !cancelled else { return nil }
    if !inFlight && !paused && pending.isEmpty {
      inFlight = true
      return payload
    }
    pending.append(payload)
    return nil
  }

  func requeueInFlight(_ batch: Data) {
    condition.lock()
    defer { condition.unlock() }
    inFlight = false
    guard !cancelled else {
      pending.removeAll(keepingCapacity: false)
      condition.broadcast()
      return
    }
    if !batch.isEmpty {
      if pending.isEmpty {
        pending = batch
      } else {
        var combined = Data(capacity: batch.count + pending.count)
        combined.append(batch)
        combined.append(pending)
        pending = combined
      }
    }
    condition.broadcast()
  }

  func completeInFlight() -> Data? {
    condition.lock()
    defer { condition.unlock() }
    inFlight = false
    guard !cancelled else {
      pending.removeAll(keepingCapacity: false)
      condition.broadcast()
      return nil
    }
    if paused || pending.isEmpty {
      condition.broadcast()
      return nil
    }
    let next = pending
    pending = Data()
    inFlight = true
    condition.broadcast()
    return next
  }

  func setPaused(_ value: Bool) -> Data? {
    condition.lock()
    defer { condition.unlock() }
    paused = value
    if paused {
      condition.broadcast()
      return nil
    }
    guard !cancelled, !inFlight, !pending.isEmpty else {
      condition.broadcast()
      return nil
    }
    let next = pending
    pending = Data()
    inFlight = true
    condition.broadcast()
    return next
  }

  var hasPendingOrInFlight: Bool {
    condition.lock()
    defer { condition.unlock() }
    return inFlight || !pending.isEmpty
  }

  func waitUntilDrained() {
    condition.lock()
    while !cancelled && !paused && (inFlight || !pending.isEmpty) {
      condition.wait()
    }
    condition.unlock()
  }

  func cancel() {
    condition.lock()
    cancelled = true
    inFlight = false
    pending.removeAll(keepingCapacity: false)
    condition.broadcast()
    condition.unlock()
  }
}

final class Screen: UIViewController, WKScriptMessageHandler, WKNavigationDelegate, UIGestureRecognizerDelegate, UIEditMenuInteractionDelegate {
  static let surface = UIColor(red: 10 / 255, green: 20 / 255, blue: 26 / 255, alpha: 1)
  let client: ClientProfile
  let target: Int64
  private let session: RemoteSession?
  private let touchPaging: Bool
  private let heading: String
  private let status = UILabel()
  private let latency = UILabel()
  private let statusBar = UIStackView()
  private weak var navigationStatus: TerminalNavigationStatus?
  private var island: IslandReporting?
  private var activityState = TerminalActivityState()
  private var backgrounded = false
  private var expiry: Timer?
  private var completed = false
  private var generation = 0
  private var navigation: WKNavigation?
  private var recoveryEnabled = false
  private var retryCount = 0
  private var retryTask: Task<Void, Never>?
  private var resumeCheck: Task<Void, Never>?
  private var resumedAt: Date?
  private var verifyingConnection = false
  private var previouslyConnected = false
  private var connectedAt: Date?
  private var displayPump: TerminalDisplayPump?
  private let displayEncoder = DispatchQueue(label: "dev.tmuxlink.terminal-display", qos: .userInitiated)
  private var displayDeadline: Timer?
  private var displayStartedAt = Date()
  private let selectionFeedback = UISelectionFeedbackGenerator()
  private let linkImpactFeedback = UIImpactFeedbackGenerator(style: .light)
  private var attachedClientPID: UInt32?
  private var webPageLoaded = false
  private let transportBadge = UILabel()
  private var shortcuts: ShortcutDrawer!
  private weak var uploadFlow: SessionUploadFlow?
  private weak var uploadController: UIViewController?
  private let leave: (() -> Void)?
  private weak var edgeBackSwipe: UISwipeGestureRecognizer?
  private weak var contentBackSwipe: UISwipeGestureRecognizer?
  private lazy var editMenu = UIEditMenuInteraction(delegate: self)
  private var menuSnapshot: (text: String, offset: Int, selected: String)?
  private var clipboardInput: Task<Bool, Never>?
  private var clipboardEpoch = 0
  private var clipboardSequence = 0
  private weak var clipboardConfirmation: UIAlertController?
  private var pendingMultiline: (text: String, epoch: Int)?
  private var scrollOrigin = CGPoint.zero
  private var lastScrollDistance: CGFloat = 0
  private var firstScrollStep = true
  private let input = DispatchQueue(label: "dev.tmuxlink.terminal-input")
  private var pendingBytes = 0
  private var ready = false
  private var web: TerminalWebView!
  private var viewport: TerminalViewport!
  private var fd: Int32 = -1
  private var started = false
  private var active = true
  private var dimensions: (UInt16, UInt16)?
  private var sentDimensions: (UInt16, UInt16)?
  init(
    client: ClientProfile, session: RemoteSession?,
    navigationStatus: TerminalNavigationStatus? = nil, leave: (() -> Void)? = nil
  ) {
    self.leave = leave
    self.client = client
    self.session = session
    self.navigationStatus = navigationStatus
    touchPaging = session?.touchPaging == true
    target = session?.id ?? -1
    heading = session?.name ?? client.name
    super.init(nibName: nil, bundle: nil)
  }
  required init?(coder: NSCoder) { fatalError() }
  override func viewDidLoad() {
    super.viewDidLoad()
    title = heading
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    config.userContentController.add(self, name: "terminal")
    web = TerminalWebView(frame: .zero, configuration: config)
    web.typingKeyboard.isUserInteractionEnabled = false
    web.typingKeyboard.onText = { [weak self] text in self?.sendTerminalKey(text) }
    web.shortcutBar.onPaste = { [weak self] providers in self?.pasteFromProviders(providers) }
    web.shortcutBar.press = { [weak self] key in self?.press(key) }
    web.shortcutBar.hideKeyboard = { [weak self] in self?.setKeyboardVisible(false) }
    web.navigationDelegate = self
    web.isOpaque = false
    web.underPageBackgroundColor = Self.surface
    web.scrollView.contentInsetAdjustmentBehavior = .never
    web.scrollView.isScrollEnabled = false
    viewport = TerminalViewport(web: web)
    viewport.accessibilityIdentifier = "terminal.viewport"
    view.backgroundColor = Self.surface
    statusBar.isHidden = navigationStatus != nil
    let accent = UIColor(red: 0.47, green: 0.91, blue: 0.79, alpha: 1)
    let pan = UIPanGestureRecognizer(target: self, action: #selector(scrollTerminal(_:)))
    pan.maximumNumberOfTouches = 1
    pan.delegate = self
    web.addGestureRecognizer(pan)
    let hold = UILongPressGestureRecognizer(target: self, action: #selector(selectText(_:)))
    hold.minimumPressDuration = 0.45
    web.addGestureRecognizer(hold)
    web.addInteraction(editMenu)
    pan.require(toFail: hold)
    status.font = .preferredFont(forTextStyle: .caption1)
    status.adjustsFontForContentSizeCategory = true
    status.textColor = accent
    status.numberOfLines = 2
    status.accessibilityIdentifier = "terminal.connection"
    status.text = "◌  正在连接"
    latency.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
    latency.textColor = .secondaryLabel
    latency.accessibilityIdentifier = "terminal.latency"
    transportBadge.font = .monospacedSystemFont(ofSize: 11, weight: .semibold)
    transportBadge.textColor = .secondaryLabel
    let bar = statusBar
    [status, transportBadge, latency].forEach(bar.addArrangedSubview)
    bar.alignment = .center
    bar.spacing = 10
    bar.isLayoutMarginsRelativeArrangement = true
    bar.directionalLayoutMargins = .init(top: 5, leading: 7, bottom: 5, trailing: 7)
    bar.isUserInteractionEnabled = true
    bar.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(handleStatusBarTap)))
    status.setContentHuggingPriority(.defaultLow, for: .horizontal)
    transportBadge.setContentHuggingPriority(.required, for: .horizontal)
    latency.setContentHuggingPriority(.required, for: .horizontal)
    latency.setContentCompressionResistancePriority(.required, for: .horizontal)
    web.shortcutBar.isHidden = true
    web.typingKeyboard.isHidden = true
    let stack = UIStackView(arrangedSubviews: [bar, viewport!, web.shortcutBar, web.typingKeyboard])
    stack.axis = .vertical
    view.addSubview(stack)
    stack.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      stack.topAnchor.constraint(equalTo: view.topAnchor),
      stack.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      stack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
      stack.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
    ])
    shortcuts = ShortcutDrawer(in: viewport, accent: accent, leave: leave,
                               reconnect: { [weak self] in self?.manualReconnect() },
                               upload: { [weak self] in self?.chooseUpload() }) { [weak self] key in self?.press(key) }
    shortcuts.onQuickInput = { [weak self] phrase in self?.sendQuickInput(phrase) }
    if leave != nil {
      let edge = UISwipeGestureRecognizer(target: self, action: #selector(leaveSession))
      edge.direction = .right
      edge.delegate = self
      web.addGestureRecognizer(edge)
      edgeBackSwipe = edge
      let left = UISwipeGestureRecognizer(target: self, action: #selector(leaveSession))
      left.direction = .left
      left.delegate = self
      web.addGestureRecognizer(left)
      contentBackSwipe = left
    }
    loadTerminalPage()
    NotificationCenter.default.addObserver(self, selector: #selector(sceneChanged(_:)),
                                          name: UIScene.didEnterBackgroundNotification, object: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(sceneChanged(_:)),
                                          name: UIScene.didActivateNotification, object: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(networkPathChanged(_:)),
                                          name: .tmuxLinkNetworkPathChanged, object: nil)
  }

  @objc private func sceneChanged(_ notification: Notification) {
    guard let scene = notification.object as? UIScene, scene === viewIfLoaded?.window?.windowScene else { return }
    if notification.name == UIScene.didEnterBackgroundNotification { pauseStatus() }
    else { resumeStatus() }
  }

  @objc private func networkPathChanged(_ notification: Notification) {
    guard active, !backgrounded else { return }
    let satisfied = (notification.userInfo?["satisfied"] as? Bool) ?? true
    let interfaceChanged = (notification.userInfo?["interfaceChanged"] as? Bool) ?? false
    guard satisfied else { return }
    if completed {
      // Network just switched or came back online: wake immediately instead of
      // waiting out an old exponential backoff timer.
      retryTask?.cancel()
      retryTask = nil
      retryCount = 0
      recoveryEnabled = true
      scheduleRecovery()
    } else if ready && interfaceChanged {
      // Active interface switched (e.g. Wi-Fi <-> 4G/5G): probe the live SSH
      // channel right away with a short deadline so a blackholed socket reattaches
      // within ~3.5s instead of waiting for the full heartbeat timeout.
      checkResumedConnection(timeoutSeconds: 3.5)
      send(3, Data())
    }
  }
  private func chooseUpload() {
    guard active, ready, !backgrounded, !verifyingConnection, presentedViewController == nil else { return }
    let flow = SessionUploadFlow(client: client) { [weak self] in
      guard let self else { throw CancellationError() }
      return try await self.uploadTarget()
    }
    let host = UIHostingController(rootView: SessionUploadView(flow: flow))
    host.modalPresentationStyle = .pageSheet
    host.sheetPresentationController?.detents = [.medium(), .large()]
    uploadFlow = flow
    uploadController = host
    present(host, animated: true) { [weak self, weak host, weak flow] in
      guard let host, self?.presentedViewController === host else { return }
      flow?.begin()
    }
  }

  private func uploadTarget() async throws -> RemoteSession {
    guard let session, session.id >= 0 else { throw RelayError("请从会话列表打开一个具名会话后再上传。") }
    guard active, ready, !backgrounded, !verifyingConnection else { throw RelayError("请等待终端恢复连接后再上传。") }
    let attempt = generation
    let rows = try await SessionDirectory.fetch(client)
    try Task.checkCancellation()
    guard let current = rows.first(where: { Self.sameSession(session, $0) }) else {
      throw RelayError("会话已变化，请返回会话列表重新打开。")
    }
    guard current.uploadVersion == 1 else { throw RelayError("请更新节点上的 tmux-link-agent 后再上传。") }
    guard let pid = attachedClientPID, let instance = current.managedInstance, !instance.isEmpty,
          let directory = current.directory, directory.hasPrefix("/") else {
      throw RelayError("无法核对当前窗格与目录，请返回会话列表重新进入。")
    }
    let pane = try await TerminalTransport.attachedPane(client, sessionID: session.id, attachPID: pid)
    try Task.checkCancellation()
    guard isCurrent(attempt), ready, !backgrounded, !verifyingConnection, attachedClientPID == pid,
          session.id == pane.id, instance == pane.instance else {
      throw RelayError("终端当前显示的窗格已切换，请从列表重新进入目标会话。")
    }
    return current
  }

  @objc private func handleStatusBarTap() {
    guard active, completed else { return }
    manualReconnect()
  }

  private func manualReconnect() {
    guard active, !backgrounded else { return }
    NativeWebSocketBridge.retireConnections()
    retryTask?.cancel()
    retryTask = nil
    retryCount = 0
    recoveryEnabled = true
    if !completed {
      finish("正在重新连接", recoverable: true)
    } else {
      scheduleRecovery()
    }
  }

  // tmux treats "text + Return" arriving in a single chunk as a paste: the
  // Return is swallowed (and can surface as a stray space), so the agent never
  // sees a submit. Strip any padding and return the two input events separately.
  static func quickInputFrames(_ phrase: String) -> [String] {
    let text = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return [] }
    return [text, TerminalKey.enter.rawValue]
  }

  // Unlike an agent reply, a quick phrase does not need a detected foreground
  // agent: it is typed into whatever is at the prompt and then submitted.
  private func sendQuickInput(_ phrase: String) {
    guard ready, !verifyingConnection, !backgrounded else { return }
    let frames = Self.quickInputFrames(phrase)
    guard let text = frames.first else { return }
    let attempt = generation
    sendTerminalKey(text)
    if frames.count > 1 {
      // Give tmux longer than assume-paste-time (1 ms by default, often raised)
      // to flush the phrase before Return arrives as its own keystroke.
      Task { @MainActor [weak self] in
        try? await Task.sleep(nanoseconds: 100_000_000)
        guard let self, self.isCurrent(attempt) else { return }
        self.sendTerminalKey(TerminalKey.enter.rawValue)
      }
    }
    selectionFeedback.selectionChanged()
  }

  private func setKeyboardVisible(_ visible: Bool) {
    guard web.typingKeyboard.isHidden == visible else { return }
    UIView.performWithoutAnimation {
      web.shortcutBar.isHidden = !visible
      web.typingKeyboard.isHidden = !visible
      view.layoutIfNeeded()
    }
    web.evaluateJavaScript(visible ? "trackKeyboardCursor(true)" : "trackKeyboardCursor(false); term.blur()",
                           completionHandler: nil)
  }

  func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
    guard let pan = recognizer as? UIPanGestureRecognizer else { return true }
    let velocity = pan.velocity(in: web)
    return ready && abs(velocity.y) > abs(velocity.x)
  }

  func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
    // A left swipe starting at the right edge belongs exclusively to the shortcut drawer.
    let x = touch.location(in: viewport).x
    if recognizer === edgeBackSwipe { return x <= 28 }
    return recognizer !== contentBackSwipe || x < viewport.bounds.maxX - 32
  }

  @objc private func leaveSession() { leave?() }

  @objc private func selectText(_ gesture: UILongPressGestureRecognizer) {
    guard gesture.state == .began else { return }
    let point = gesture.location(in: web)
    web.callAsyncJavaScript("return selectionSnapshot(x, y)", arguments: ["x": point.x, "y": point.y],
                            in: nil, in: .page) { [weak self] result in
      guard let self, active, view.window != nil, presentedViewController == nil,
            case .success(let value) = result, let snapshot = value as? [String: Any],
            let text = snapshot["text"] as? String, let offset = snapshot["offset"] as? Int
      else { return }
      if snapshot["atCursor"] as? Bool == true && ready {
        menuSnapshot = (text, offset, snapshot["selected"] as? String ?? "")
        editMenu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: point))
      } else { showSelection(text, offset) }
    }
  }

  private func showSelection(_ text: String, _ offset: Int) {
    let sheet = UINavigationController(rootViewController: TerminalTextSelection(text: text, offset: offset))
    sheet.overrideUserInterfaceStyle = .dark
    sheet.sheetPresentationController?.prefersGrabberVisible = true
    present(sheet, animated: true)
  }

  func editMenuInteraction(_ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration,
                           suggestedActions: [UIMenuElement]) -> UIMenu? {
    guard let snapshot = menuSnapshot else { return nil }
    let attempt = generation
    var actions: [UIMenuElement] = []
    if !snapshot.selected.isEmpty {
      actions.append(UIAction(title: "复制", image: UIImage(systemName: "doc.on.doc")) { _ in
        UIPasteboard.general.string = snapshot.selected
      })
    }
    actions += [
      UIAction(title: "粘贴", image: UIImage(systemName: "doc.on.clipboard")) { [weak self] _ in
        guard let self, isCurrent(attempt), ready, !verifyingConnection, !backgrounded else { return }
        // UIPasteboard.general.string makes iOS ask for paste permission on
        // every cross-app paste. hasStrings is notification-free, and item
        // providers load lazily through the same path as the keyboard button.
        guard UIPasteboard.general.hasStrings else {
          clipboardNotice("剪贴板没有可粘贴的文字")
          return
        }
        pasteFromProviders(UIPasteboard.general.itemProviders)
      },
      UIAction(title: "选取并复制", image: UIImage(systemName: "text.cursor")) { [weak self] _ in
        self?.showSelection(snapshot.text, snapshot.offset)
      }
    ]
    return UIMenu(children: actions)
  }

  func editMenuInteraction(_ interaction: UIEditMenuInteraction, willDismissMenuFor configuration: UIEditMenuConfiguration,
                           animator: UIEditMenuInteractionAnimating) {
    menuSnapshot = nil
  }

  // UIPasteControl hands over item providers, so a paste from the keyboard does
  // not trigger the system clipboard prompt that a direct read would.
  private func pasteFromProviders(_ providers: [NSItemProvider]) {
    guard let provider = providers.first(where: { $0.canLoadObject(ofClass: NSString.self) }) else {
      clipboardNotice("剪贴板没有可粘贴的文字")
      return
    }
    queueClipboardAction { [weak self] epoch in
      guard let self else { return false }
      let text: String? = await withCheckedContinuation { continuation in
        provider.loadObject(ofClass: NSString.self) { item, _ in
          continuation.resume(returning: item as? String)
        }
      }
      guard validClipboard(epoch) else { return false }
      guard let text else {
        clipboardNotice("无法读取剪贴板文字")
        return false
      }
      return await insertClipboardText(text, epoch: epoch)
    }
  }

  private func queueClipboardText(_ text: String, confirmed: Bool = false) {
    queueClipboardAction(dismissingConfirmation: confirmed) { [weak self] epoch in
      await self?.insertClipboardText(text, epoch: epoch, confirmed: confirmed) ?? false
    }
  }

  // Providers can load asynchronously (e.g. Universal Clipboard). A quick tap on
  // Return must reach the PTY after the paste, including when two pastes are queued.
  private func queueClipboardAction(afterSuccess: Bool = false, dismissingConfirmation: Bool = false,
                                    _ action: @escaping @MainActor (Int) async -> Bool) {
    let epoch = clipboardEpoch
    guard validClipboard(epoch), presentedViewController == nil || dismissingConfirmation else { return }
    let prior = clipboardInput
    clipboardSequence &+= 1
    let sequence = clipboardSequence
    clipboardInput = Task { [weak self] in
      let previousSucceeded = await prior?.value ?? true
      guard let self, validClipboard(epoch) else { return false }
      defer { if clipboardSequence == sequence { clipboardInput = nil } }
      guard (!afterSuccess || previousSucceeded), presentedViewController == nil || dismissingConfirmation else { return false }
      return await action(epoch)
    }
  }

  private func validClipboard(_ epoch: Int) -> Bool {
    active && ready && !completed && !backgrounded && !verifyingConnection && epoch == clipboardEpoch
  }

  private func invalidateClipboard() {
    clipboardEpoch &+= 1
    pendingMultiline = nil
    if let clipboardConfirmation, presentedViewController === clipboardConfirmation {
      clipboardConfirmation.dismiss(animated: false)
    }
    clipboardInput?.cancel()
    clipboardInput = nil
  }

  private func clipboardNotice(_ message: String) {
    guard presentedViewController == nil else { return }
    let alert = UIAlertController(title: message, message: nil, preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: "好", style: .default))
    present(alert, animated: true)
  }

  func confirmClipboardPaste() {
    guard let request = pendingMultiline else { return }
    pendingMultiline = nil
    guard validClipboard(request.epoch) else { return }
    queueClipboardText(request.text, confirmed: true)
  }

  private func insertClipboardText(_ text: String, epoch: Int, confirmed: Bool = false) async -> Bool {
    guard validClipboard(epoch), !text.isEmpty else { return false }
    guard text.utf8.count <= Self.inputLimit else {
      clipboardNotice("文字超出输入缓冲区，请分段粘贴")
      return false
    }
    let result = try? await web.callAsyncJavaScript("return pasteTerminal(text, confirmed, true)",
      arguments: ["text": text, "confirmed": confirmed], in: nil, contentWorld: .page)
    guard validClipboard(epoch), let response = result as? [String: Any] else { return false }
    if response["confirm"] as? Bool == true {
      guard presentedViewController == nil else { return false }
      let alert = UIAlertController(title: "粘贴多行？", message: "当前程序可能把行间换行当成回车，立即执行前面的行。", preferredStyle: .alert)
      clipboardConfirmation = alert
      pendingMultiline = (text, epoch)
      alert.addAction(UIAlertAction(title: "取消", style: .cancel) { [weak self, weak alert] _ in
        guard let self, let alert, clipboardConfirmation === alert else { return }
        pendingMultiline = nil
      })
      alert.addAction(UIAlertAction(title: "粘贴多行", style: .default) { [weak self, weak alert] _ in
        guard let self, let alert, clipboardConfirmation === alert else { return }
        confirmClipboardPaste()
      })
      present(alert, animated: true)
      return false
    }
    guard let encoded = response["data"] as? String, !encoded.isEmpty else { return false }
    let bytes = Data(encoded.utf8)
    let frames = (bytes.count + 16_383) / 16_384
    guard bytes.count + 5 * frames <= Self.inputLimit - pendingBytes else {
      clipboardNotice("文字超出输入缓冲区，请分段粘贴")
      return false
    }
    sendInput(bytes)
    return !completed
  }

  @objc private func scrollTerminal(_ pan: UIPanGestureRecognizer) {
    guard ready else { return }
    let dy = pan.translation(in: viewport).y
    switch pan.state {
    case .began:
      let point = pan.location(in: viewport)
      scrollOrigin = viewport.relativeGridPoint(CGPoint(x: point.x, y: point.y - dy))
      lastScrollDistance = 0
      firstScrollStep = true
    case .changed, .ended: break
    default: return
    }
    let steps = Int((dy - lastScrollDistance) / 20)
    guard steps != 0 else { return }
    lastScrollDistance += CGFloat(steps) * 20
    web.callAsyncJavaScript("scrollRemote(x, y, steps, first)", arguments: [
      "x": scrollOrigin.x, "y": scrollOrigin.y, "steps": steps, "first": firstScrollStep
    ], in: nil, in: .page, completionHandler: nil)
    firstScrollStep = false
  }

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    // SwiftUI keeps a popped NavigationStack destination's status-bar
    // preference, so the window root owns it and the visible terminal toggles it.
    RootHostingController.shared?.setStatusBarHidden(true)
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    RootHostingController.shared?.setStatusBarHidden(false)
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    startIslandIfAvailable()
  }

  private func startIslandIfAvailable() {
    guard #available(iOS 16.1, *), island == nil, active, !completed, viewIfLoaded?.window != nil
    else { return }
    island = TerminalIsland(activityState) { [weak self] _ in self?.renderStatus() }
  }

  private func renderStatus() {
    guard active, !completed else { return }
    let state = activityState.display(at: Date())
    if state.phase == .paused {
      status.text = "◌  等待更新"
      latency.text = "RTT —"
      latency.accessibilityLabel = "等待新的延迟测量"
      latency.textColor = .secondaryLabel
    } else {
      status.text = (state.phase == .ready ? "●  " : "◌  ") + state.phase.title
      if state.phase == .ready {
        latency.text = "RTT " + state.latencyText
        latency.textColor = state.timedOut ? .systemOrange : .secondaryLabel
        if state.timedOut {
          latency.accessibilityLabel = "会话延迟测量超时"
        } else if let ms = state.milliseconds {
          latency.accessibilityLabel = "会话往返延迟 " + String(ms) + " 毫秒"
        } else {
          latency.accessibilityLabel = "正在测量会话往返延迟"
        }
      }
    }
    navigationStatus?.update(state)
  }

  private func refreshStatus(immediately: Bool = false) {
    renderStatus()
    expiry?.invalidate()
    let remaining = activityState.staleDate.timeIntervalSinceNow
    if remaining > 0 && !backgrounded {
      expiry = Timer.scheduledTimer(withTimeInterval: remaining, repeats: false) { [weak self] _ in
        self?.renderStatus()
      }
    }
    if #unavailable(iOS 16.2) { activityState.historical = backgrounded }
    island?.publish(activityState, immediately: immediately || backgrounded)
  }

  @objc private func pauseStatus() {
    guard active, !backgrounded else { return }
    backgrounded = true
    invalidateClipboard()
    uploadFlow?.enteredBackground()
    if !completed {
      recoveryEnabled = true
    }
    resumeCheck?.cancel()
    if let retryTask {
      retryTask.cancel()
      self.retryTask = nil
    }
    displayDeadline?.invalidate()
    displayDeadline = nil
    _ = displayPump?.setPaused(true)
    // Flush any coalesced reading with its original deadline before suspension.
    if !completed { refreshStatus(immediately: true) }
  }

  @objc private func resumeStatus() {
    guard active, backgrounded else { return }
    backgrounded = false
    if completed {
      scheduleRecovery()
      return
    }
    if !started, navigation == nil {
      if webPageLoaded {
        reconnectInPlace()
      } else {
        loadTerminalPage()
      }
    }
    displayStartedAt = Date()
    resumeDisplay()
    if webPageLoaded {
      web.evaluateJavaScript("window.refreshTerminal?.()", completionHandler: nil)
    }
    if recoveryEnabled && ready {
      checkResumedConnection()
      // Ask Rust to probe the SSH link right away instead of waiting up to 5s.
      send(3, Data())
    }
    refreshStatus(immediately: true)
    startIslandIfAvailable()
  }

  private func checkResumedConnection(timeoutSeconds: Double = 5.0) {
    // A suspended TCP connection may look writable until the next SSH ping.
    // Once its last reading is stale, enable typing only after a new reading.
    resumedAt = Date()
    verifyingConnection = activityState.staleDate <= Date()
    setInputEnabled(!verifyingConnection)
    let attempt = generation
    resumeCheck?.cancel()
    let waitNs = UInt64(max(1.0, timeoutSeconds) * 1_000_000_000)
    resumeCheck = Task { [weak self] in
      do { try await Task.sleep(nanoseconds: waitNs) } catch { return }
      guard let self, isCurrent(attempt), !backgrounded, resumedAt != nil else { return }
      finish("原连接未响应")
    }
  }

  private func setInputEnabled(_ enabled: Bool) {
    shortcuts?.setReady(enabled)
    web?.shortcutBar.setReady(enabled)
    web?.typingKeyboard.isUserInteractionEnabled = enabled
  }

  private var pagingMode: String {
    touchPaging ? "agent" : target >= 0 ? "tmux" : "keys"
  }

  private func loadTerminalPage() {
    webPageLoaded = false
    dimensions = nil
    sentDimensions = nil
    let bridge = web.configuration.userContentController
    bridge.removeAllUserScripts()
    bridge.addUserScript(WKUserScript(
      source: "window.touchPaging = '\(pagingMode)'; window.terminalConnectionID = \(generation)",
      injectionTime: .atDocumentStart, forMainFrameOnly: true))
    let file = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "assets")!
    navigation = web.loadFileURL(file, allowingReadAccessTo: file.deletingLastPathComponent())
  }

  private func reconnectInPlace() {
    guard active, !completed, !started, !backgrounded else { return }
    guard webPageLoaded else {
      loadTerminalPage()
      return
    }
    let attempt = generation
    sentDimensions = nil
    web.callAsyncJavaScript("window.prepareReconnect?.(id, paging)",
                            arguments: ["id": attempt, "paging": pagingMode],
                            in: nil, in: .page) { [weak self] result in
      guard let self, self.isCurrent(attempt), !self.started, !self.backgrounded else { return }
      if case .failure = result {
        self.loadTerminalPage()
      } else {
        self.startSessionTransport()
      }
    }
  }

  private func isCurrent(_ attempt: Int) -> Bool {
    active && !completed && generation == attempt
  }

  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    guard active else { return }
    webPageLoaded = false
    if completed {
      if !backgrounded { scheduleRecovery() }
      return
    }
    finish("终端画面已暂停", recoverable: true)
  }

  func webView(_ webView: WKWebView, didFailProvisionalNavigation failed: WKNavigation!, withError error: Error) {
    guard let failed, navigation === failed else { return }
    webPageLoaded = false
    finish("终端页面加载失败")
  }

  func webView(_ webView: WKWebView, didFail failed: WKNavigation!, withError error: Error) {
    guard let failed, navigation === failed else { return }
    webPageLoaded = false
    finish("终端页面加载失败")
  }

  func webView(
    _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
    decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
  ) {
    let local = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "assets")
    guard action.request.url != local else {
      decisionHandler(.allow)
      return
    }
    // Never replace the terminal page with a link target. Open it in an in-app
    // browser so the PTY keeps its connection and the session stays attached.
    if action.navigationType == .linkActivated,
       let raw = action.request.url?.absoluteString, let url = Self.externalLink(raw) {
      DispatchQueue.main.async { [weak self] in self?.openExternalLink(url) }
    }
    decisionHandler(.cancel)
  }

  // Terminal output is untrusted: only ordinary web links may leave the app.
  static func externalLink(_ raw: String) -> URL? {
    guard raw.count <= 2048, let url = URL(string: raw),
          let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
          let host = url.host, !host.isEmpty else { return nil }
    return url
  }

  private func openExternalLink(_ url: URL) {
    guard view.window != nil else { return }
    // A leftover sheet (or a browser opened earlier) would silently swallow
    // the present call. Replace it instead of dropping the tap.
    if let presented = presentedViewController {
      presented.dismiss(animated: false) { [weak self] in self?.presentBrowser(url) }
      return
    }
    presentBrowser(url)
  }

  private func presentBrowser(_ url: URL) {
    guard presentedViewController == nil, view.window != nil else {
      // Never let the tap disappear: fall back to the system browser, which
      // also has the user's Google sign-in state for OAuth pages.
      UIApplication.shared.open(url, options: [:])
      return
    }
    linkImpactFeedback.impactOccurred()
    let browser = SFSafariViewController(url: url)
    browser.overrideUserInterfaceStyle = .dark
    browser.preferredControlTintColor = UIColor(red: 0.47, green: 0.91, blue: 0.79, alpha: 1)
    browser.dismissButtonStyle = .close
    present(browser, animated: true)
  }
  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    guard active, !completed, self.navigation === navigation else { return }
    self.navigation = nil
    webPageLoaded = true
    guard !started, !backgrounded else { return }
    startSessionTransport()
  }

  private func startSessionTransport() {
    guard active, !completed, !started, !backgrounded else { return }
    started = true
    let attempt = generation
    var pair: [Int32] = [-1, -1]
    guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
      finish("本地连接失败")
      return
    }
    fd = pair[0]
    var one: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    let reader = dup(fd)
    let worker = pair[1]
    guard reader >= 0 else {
      close(worker)
      finish("本地连接失败")
      return
    }
    let connection: TerminalTransport
    do { connection = try TerminalTransport(client) } catch {
      close(reader)
      close(worker)
      recoveryEnabled = false
      finish(error.localizedDescription, recoverable: false)
      return
    }
    let hasIdentity = connection.identity != nil
    let trackAgent = session?.agentContextVersion == 1 && target >= 0
    let pump = TerminalDisplayPump()
    displayPump = pump
    let result = Task.detached(priority: .userInitiated) { [target] in
      connection.run(worker, target: target, fitInitialGrid: true, contextPID: trackAgent ? 0 : nil)
    }
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let stream = FileHandle(fileDescriptor: reader, closeOnDealloc: true)
      do {
        while let (kind, payload) = try Self.readFrame(from: stream) {
          if kind == 1 {
            let stage = String(decoding: payload, as: UTF8.self)
            let observedAt = Date()
            DispatchQueue.main.async { [weak self] in
              guard let self, isCurrent(attempt) else { return }
              self.stage(stage, hasIdentity: hasIdentity, observedAt: observedAt)
            }
          } else if kind == 2 {
            guard payload.count == 4 else { throw RelayError("延迟数据格式错误") }
            let ms = payload.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            let observedAt = Date()
            DispatchQueue.main.async { [weak self] in
              guard let self, isCurrent(attempt) else { return }
              updateLatency(ms, observedAt: observedAt)
            }
          } else if kind == 3 && payload.isEmpty {
            DispatchQueue.main.async { [weak self] in
              guard let self, isCurrent(attempt), !backgrounded, view.window != nil, presentedViewController == nil else { return }
              let alert = UIAlertController(title: "暂时无法翻页", message: "会话仍已连接，请稍后再滑动一次。", preferredStyle: .alert)
              alert.addAction(UIAlertAction(title: "好", style: .default))
              present(alert, animated: true)
            }
          } else if kind == 4 && trackAgent && payload.count == 4 {
            let pid = payload.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            DispatchQueue.main.async { [weak self] in
              guard let self, isCurrent(attempt), attachedClientPID == nil, pid > 0 else { return }
              attachedClientPID = pid
            }
          } else if kind == 0 {
            if let batch = pump.enqueue(payload) {
              let encoded = batch.base64EncodedString()
              DispatchQueue.main.async { [weak self] in
                self?.submitEncodedDisplay(encoded, rawBatch: batch, for: pump, attempt: attempt)
              }
            }
          } else {
            throw RelayError("终端数据格式错误")
          }
        }
        pump.waitUntilDrained()
        Task { @MainActor [weak self] in
          let error = await result.value
          guard let self, isCurrent(attempt) else { return }
          finish(error ?? "会话已断开")
        }
      } catch {
        DispatchQueue.main.async { [weak self] in
          guard let self, isCurrent(attempt) else { return }
          finish(error.localizedDescription)
        }
      }
    }
  }

  private func resumeDisplay() {
    guard !backgrounded, let pump = displayPump else { return }
    if let next = pump.setPaused(false) {
      dispatchDisplayBatch(next, for: pump, attempt: generation)
    } else if pump.hasPendingOrInFlight {
      watchDisplay()
    }
  }

  private func dispatchDisplayBatch(_ batch: Data, for pump: TerminalDisplayPump, attempt: Int) {
    if batch.count < 4096 {
      submitEncodedDisplay(batch.base64EncodedString(), rawBatch: batch, for: pump, attempt: attempt)
      return
    }
    displayEncoder.async { [weak self] in
      let encoded = batch.base64EncodedString()
      DispatchQueue.main.async { [weak self] in
        self?.submitEncodedDisplay(encoded, rawBatch: batch, for: pump, attempt: attempt)
      }
    }
  }

  private func submitEncodedDisplay(_ encoded: String, rawBatch: Data, for pump: TerminalDisplayPump, attempt: Int) {
    guard isCurrent(attempt), displayPump === pump else { return }
    if backgrounded {
      pump.requeueInFlight(rawBatch)
      return
    }
    displayStartedAt = Date()
    watchDisplay()
    web.callAsyncJavaScript("await window.display(bytes)", arguments: ["bytes": encoded],
                            in: nil, in: .page) { [weak self] result in
      guard let self, self.isCurrent(attempt), self.displayPump === pump else { return }
      if case .failure = result {
        self.webPageLoaded = false
        self.finish("终端画面未能恢复")
      } else if let next = pump.completeInFlight() {
        self.dispatchDisplayBatch(next, for: pump, attempt: attempt)
      }
    }
  }

  private func watchDisplay() {
    guard !backgrounded, displayPump?.hasPendingOrInFlight == true, displayDeadline == nil else { return }
    let remaining = displayStartedAt.addingTimeInterval(15).timeIntervalSinceNow
    guard remaining > 0 else {
      webPageLoaded = false
      finish("终端显示超时")
      return
    }
    // Recheck the age of whichever frame is outstanding. A continuous stream
    // of output uses one timer per 15s, not one timer per render.
    displayDeadline = Timer.scheduledTimer(withTimeInterval: remaining, repeats: false) { [weak self] _ in
      self?.displayDeadline = nil
      self?.watchDisplay()
    }
  }

  nonisolated static func readFrame(from stream: FileHandle) throws -> (UInt8, Data)? {
    func bytes(_ count: Int, allowEOF: Bool = false) throws -> Data? {
      if count == 0 { return Data() }
      guard let first = try stream.read(upToCount: count), !first.isEmpty else {
        if allowEOF { return nil }
        throw RelayError("终端数据提前结束")
      }
      if first.count == count { return first }
      var data = Data(capacity: count)
      data.append(first)
      while data.count < count {
        guard let next = try stream.read(upToCount: count - data.count), !next.isEmpty else {
          throw RelayError("终端数据提前结束")
        }
        data.append(next)
      }
      return data
    }
    guard let header = try bytes(5, allowEOF: true) else { return nil }
    let size = header.dropFirst().reduce(0) { ($0 << 8) | Int($1) }
    guard size <= 65536, let payload = try bytes(size) else { throw RelayError("终端数据过长") }
    return (header[0], payload)
  }

  private func stage(_ stage: String, hasIdentity: Bool, observedAt: Date) {
    guard active, fd >= 0 else { return }
    guard let phase = TerminalActivityState.Phase(rawValue: stage) else { return }
    activityState.phase = phase
    activityState.mtls = hasIdentity
    activityState.observedAt = observedAt
    if phase == .ready {
      if !ready { connectedAt = Date() }
      ready = true
      previouslyConnected = true
      if recoveryEnabled, !backgrounded { checkResumedConnection() }
      statusBar.isHidden = navigationStatus != nil
      setInputEnabled(!verifyingConnection)
      if !web.typingKeyboard.isHidden {
        web.evaluateJavaScript("trackKeyboardCursor(true)", completionHandler: nil)
      }
      transportBadge.text = hasIdentity ? "mTLS · SSH" : "SSH"
    }
    if phase == .attaching || phase == .ready { resize() }
    refreshStatus()
  }

  private func updateLatency(_ ms: UInt32, observedAt: Date) {
    guard active, ready else { return }
    activityState.observedAt = observedAt
    activityState.milliseconds = ms == .max ? nil : ms
    activityState.timedOut = ms == .max
    if !backgrounded, ms != .max, resumedAt.map({ observedAt >= $0 }) ?? true {
      if verifyingConnection {
        verifyingConnection = false
        setInputEnabled(true)
      }
      resumeCheck?.cancel()
      resumeCheck = nil
      // After suspension the first frame may contain a ping sampled before
      // sleep, immediately followed by EOF. Keep recovery armed through two
      // fresh five-second heartbeat intervals.
      if resumedAt.map({ observedAt.timeIntervalSince($0) >= 12 }) ?? true {
        resumedAt = nil
        retryCount = 0
        recoveryEnabled = false
      }
    }
    refreshStatus()
  }

  func userContentController(
    _ controller: WKUserContentController, didReceive message: WKScriptMessage
  ) {
    // A link tap must still work while a reconnect changes the generation, so
    // handle it before that guard. The URL is whitelisted independently.
    if message.frameInfo.isMainFrame, let obj = message.body as? [String: Any],
       let raw = obj["openURL"] as? String, let url = Self.externalLink(raw) {
      openExternalLink(url)
      return
    }
    guard active, !completed, message.frameInfo.isMainFrame, let obj = message.body as? [String: Any],
          obj["connectionID"] as? Int == generation else {
      return
    }
    if ready, !verifyingConnection, !backgrounded, touchPaging, let direction = obj["page"] as? String, ["up", "down"].contains(direction) {
      send(2, Data([direction == "up" ? 1 : 0]))
    }
    if let cursor = obj["cursor"] as? [String: Int], let row = cursor["row"], let rows = cursor["rows"],
       rows > 0, rows <= Int(UInt16.max) {
      viewport.setCursor(row: row, rows: rows)
    }
    if obj["showKeyboard"] as? Bool == true, ready, !verifyingConnection, !backgrounded { setKeyboardVisible(true) }
    if let text = obj["pasteText"] as? String { queueClipboardText(text) }
    if let metrics = obj["layout"] as? [String: Double],
      let w = metrics["width"], let h = metrics["height"],
      let gw = metrics["gridWidth"], let gh = metrics["gridHeight"] {
      viewport.setMeasurement(area: CGSize(width: w, height: h), grid: CGSize(width: gw, height: gh))
    }
    let bytes = (obj["data"] as? String).map { Data($0.utf8) }
      ?? (obj["binary"] as? String).flatMap { Data(base64Encoded: $0) }
    if ready, !verifyingConnection, !backgrounded, let bytes {
      if clipboardInput != nil {
        // Hardware keys arrive directly from xterm, including Return after Command-V.
        queueClipboardAction(afterSuccess: true) { [weak self] epoch in
          guard let self, validClipboard(epoch) else { return false }
          sendInput(bytes)
          return !completed
        }
      } else { sendInput(bytes) }
    }
    if let cols = obj["cols"] as? Int, let rows = obj["rows"] as? Int, cols > 0, rows > 0 {
      dimensions = (UInt16(clamping: cols), UInt16(clamping: rows))
      resize()
    }
  }
  private func resize() {
    guard let (c, r) = dimensions,
          ready || (activityState.phase == .attaching && sentDimensions == nil) else { return }
    if let sentDimensions, sentDimensions == (c, r) { return }
    sentDimensions = (c, r)
    send(
      1,
      Data([
        UInt8(c >> 8), UInt8(truncatingIfNeeded: c), UInt8(r >> 8), UInt8(truncatingIfNeeded: r),
      ]))
  }
  private static let inputLimit = 1_048_576

  private func sendInput(_ bytes: Data) {
    for offset in stride(from: 0, to: bytes.count, by: 16384) {
      send(0, bytes.subdata(in: offset..<min(offset + 16384, bytes.count)))
    }
  }

  private func send(_ kind: UInt8, _ bytes: Data) {
    guard fd >= 0 else { return }
    var frame = Data(capacity: 5 + bytes.count)
    frame.append(kind)
    let size = UInt32(bytes.count).bigEndian
    withUnsafeBytes(of: size) { frame.append(contentsOf: $0) }
    frame.append(bytes)
    guard pendingBytes + frame.count <= Self.inputLimit else {
      finish("输入过多，请重新连接")
      return
    }
    let output = dup(fd)
    guard output >= 0 else {
      finish("输入通道不可用")
      return
    }
    let packet = frame
    let attempt = generation
    pendingBytes += packet.count
    input.async { [weak self] in
      defer { close(output) }
      let ok = packet.withUnsafeBytes { raw -> Bool in
        var offset = 0
        while offset < raw.count {
          let n = Darwin.send(output, raw.baseAddress!.advanced(by: offset), raw.count - offset, 0)
          if n < 0 && errno == EINTR { continue }
          guard n > 0 else { return false }
          offset += n
        }
        return true
      }
      DispatchQueue.main.async {
        guard let self, self.isCurrent(attempt) else { return }
        self.pendingBytes -= packet.count
        if !ok && self.fd >= 0 { self.finish("输入通道已断开") }
      }
    }
  }
  private func finish(_ message: String, recoverable: Bool = true) {
    guard active, !completed else { return }
    generation += 1
    completed = true
    navigation = nil
    resumeCheck?.cancel()
    resumeCheck = nil
    resumedAt = nil
    statusBar.directionalLayoutMargins.top = 5 + max(view.safeAreaInsets.top, 20)
    statusBar.isHidden = false
    navigationStatus?.update(nil)
    expiry?.invalidate()
    island?.end()
    island = nil
    lastFailure = Self.localizedFailure(message)
    status.textColor = .systemOrange
    status.text = "○  " + lastFailure
    latency.text = nil
    latency.accessibilityLabel = nil
    transportBadge.text = nil
    disconnect()
    // A long-lived connection starts its next recovery from a fresh backoff;
    // a link that drops right after connecting keeps backing off.
    if let connectedAt, Date().timeIntervalSince(connectedAt) >= 5 { retryCount = 0 }
    connectedAt = nil
    recoveryEnabled = recoverable
    scheduleRecovery()
  }

  nonisolated static func localizedFailure(_ message: String) -> String {
    let lower = message.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    switch lower {
    case "disconnected", "connection closed", "closed", "connection reset by peer", "broken pipe":
      return "连接已断开"
    case "connection refused":
      return "连接被拒绝"
    case "connection timed out", "timed out", "timeout", "the request timed out.":
      return "连接超时"
    case "network is unreachable", "no route to host":
      return "网络不可达"
    case "not connected":
      return "尚未连接"
    default:
      if lower.contains("tls error") || lower.contains("secure connection") {
        return "安全连接中断"
      }
      if lower.contains("network connection was lost") {
        return "网络连接中断"
      }
      if lower.contains("appears to be offline") {
        return "网络已离线"
      }
      if lower.contains("could not connect to the server") || lower.contains("cannot connect to host") {
        return "暂时无法连接服务器"
      }
      if lower.contains("hostname could not be found") || lower.contains("specified hostname") {
        return "网络域名解析失败"
      }
      return message
    }
  }

  nonisolated static func sameSession(_ original: RemoteSession, _ current: RemoteSession) -> Bool {
    guard original.id == current.id else { return false }
    // A pane switch and a session rename are both legitimate. The tmux server
    // PID and session creation time remain stable across both operations.
    if let originalInstance = original.managedInstance {
      let parts = originalInstance.split(separator: "-")
      guard parts.count == 4, let other = current.managedInstance?.split(separator: "-"),
            other.count == 4 else { return false }
      return parts.prefix(2).elementsEqual(other.prefix(2))
    }
    return original.name == current.name
  }

  private static let recoveryDelays: [UInt64] = [0, 1, 2, 3, 4, 5, 8]
  private var lastFailure = "连接已断开"

  private func scheduleRecovery() {
    guard active, completed, !backgrounded, retryTask == nil, recoveryEnabled else { return }
    let attempt = generation
    let tryIndex = retryCount
    let delay = Self.recoveryDelays[min(tryIndex, Self.recoveryDelays.count - 1)]
    retryCount += 1
    status.textColor = .secondaryLabel
    status.text = tryIndex < 2
      ? "◌  " + lastFailure + "，正在自动重连…"
      : "◌  " + lastFailure + "，正在自动重连（点此立即重试）"
    retryTask = Task { [weak self, client, session] in
      if delay > 0 {
        do { try await Task.sleep(nanoseconds: delay * 1_000_000_000) }
        catch { return }
      }
      // Go straight to terminal re-attach on the first retries so brief network
      // handovers recover in a single RTT. Only verify session existence after
      // repeated failures.
      if tryIndex >= 3, let session {
        do {
          let sessions = try await SessionDirectory.fetch(client)
          try Task.checkCancellation()
          guard sessions.contains(where: { Self.sameSession(session, $0) }) else {
            guard let self, active, generation == attempt else { return }
            retryTask = nil
            recoveryEnabled = false
            status.textColor = .systemOrange
            status.text = "○  原会话已结束或已更换，请返回会话列表"
            return
          }
        } catch {
          guard let self, !Task.isCancelled, active, generation == attempt else { return }
          retryTask = nil
          lastFailure = Self.localizedFailure(error.localizedDescription)
          scheduleRecovery()
          return
        }
      }
      guard let self, !Task.isCancelled, active, !backgrounded, generation == attempt else { return }
      retryTask = nil
      completed = false
      started = false
      sentDimensions = nil
      activityState = TerminalActivityState()
      status.textColor = .secondaryLabel
      statusBar.directionalLayoutMargins.top = 5 + max(view.safeAreaInsets.top, 20)
      statusBar.isHidden = false
      startIslandIfAvailable()
      refreshStatus(immediately: true)
      reconnectInPlace()
    }
  }

  private func disconnect() {
    invalidateClipboard()
    uploadFlow?.cancel()
    if let uploadController, presentedViewController === uploadController { dismiss(animated: false) }
    uploadFlow = nil
    uploadController = nil
    ready = false
    verifyingConnection = false
    pendingBytes = 0
    displayDeadline?.invalidate()
    displayDeadline = nil
    displayPump?.cancel()
    displayPump = nil
    attachedClientPID = nil
    setInputEnabled(false)
    if fd >= 0 {
      shutdown(fd, SHUT_RDWR)
      close(fd)
      fd = -1
    }
  }
  private func press(_ key: String) {
    guard ready else { return }
    sendTerminalKey(key)
    selectionFeedback.selectionChanged()
  }

  private func sendTerminalKey(_ key: String) {
    guard ready, !verifyingConnection, !backgrounded else { return }
    if clipboardInput != nil {
      queueClipboardAction(afterSuccess: true) { [weak self] epoch in
        guard let self, validClipboard(epoch) else { return false }
        let result = try? await web.callAsyncJavaScript("return captureTerminalData(() => pressTerminalKey(key))",
          arguments: ["key": key], in: nil, contentWorld: .page)
        guard validClipboard(epoch), let encoded = result as? String else { return false }
        sendInput(Data(encoded.utf8))
        return !completed
      }
      return
    }
    web.callAsyncJavaScript("pressTerminalKey(key)", arguments: ["key": key], in: nil, in: .page, completionHandler: nil)
  }
  override func accessibilityPerformEscape() -> Bool {
    guard let leave else { return super.accessibilityPerformEscape() }
    leave()
    return true
  }
  override var keyCommands: [UIKeyCommand]? {
    let escape = UIKeyCommand(
      input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(escapeKey))
    escape.wantsPriorityOverSystemBehavior = true
    return [escape]
  }
  @objc private func escapeKey() {
    press("\u{1b}")
  }
  func stop() {
    active = false
    retryTask?.cancel()
    resumeCheck?.cancel()
    expiry?.invalidate()
    island?.end()
    island = nil
    NotificationCenter.default.removeObserver(self)
    disconnect()
    web?.configuration.userContentController.removeScriptMessageHandler(forName: "terminal")
  }
}
