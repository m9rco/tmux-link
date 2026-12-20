import UIKit

// The drawer overlays the terminal. Its position never participates in PTY sizing.
final class ShortcutDrawer: UIView, UIGestureRecognizerDelegate {
  struct QuickInput: Equatable {
    enum Group {
      case workflow
      case git
      case command
    }

    let title: String
    let phrase: String
    let symbol: String?
    let group: Group
    let emphasized: Bool

    var identifier: String {
      "terminal.quick." + phrase.lowercased().filter { $0.isLetter || $0.isNumber }
    }
  }

  private let panel = UIScrollView()
  private let dismiss = UIButton(type: .custom)
  private let reveal = UIButton(type: .custom)
  private let keys = UIStackView()
  private var readyButtons: [UIButton] = []
  private var isOpen = false
  private lazy var pan = UIPanGestureRecognizer(target: self, action: #selector(drag(_:)))
  var onQuickInput: ((String) -> Void)?

  // Short, self-contained phrases that work across interactive CLI agents.
  // Sent verbatim plus Return as separate input events.
  static let quickInputs: [QuickInput] = [
    QuickInput(title: "继续执行", phrase: "Proceed", symbol: "play.fill", group: .workflow, emphasized: false),
    QuickInput(title: "运行测试", phrase: "Run the tests", symbol: "checkmark.shield", group: .workflow, emphasized: false),
    QuickInput(title: "修复失败", phrase: "Fix the failures", symbol: "wrench.and.screwdriver", group: .workflow, emphasized: false),
    QuickInput(title: "查看改动", phrase: "Show the diff", symbol: "doc.text.magnifyingglass", group: .workflow, emphasized: false),
    QuickInput(title: "解释方案", phrase: "Explain the plan", symbol: "lightbulb", group: .workflow, emphasized: false),
    QuickInput(title: "总结进度", phrase: "Summarize progress", symbol: "list.bullet.clipboard", group: .workflow, emphasized: false),
    QuickInput(title: "仅提交", phrase: "Commit the changes", symbol: "checkmark.circle", group: .git, emphasized: false),
    QuickInput(title: "提交并推送", phrase: "Commit and push the changes", symbol: "arrow.up.circle.fill", group: .git, emphasized: true),
    QuickInput(title: "/compact", phrase: "/compact", symbol: nil, group: .command, emphasized: false),
    QuickInput(title: "/models", phrase: "/models", symbol: nil, group: .command, emphasized: false),
  ]

  init(in viewport: UIView, accent: UIColor, leave: (() -> Void)? = nil,
       reconnect: (() -> Void)? = nil, upload: (() -> Void)? = nil, press: @escaping (String) -> Void) {
    super.init(frame: viewport.bounds)
    autoresizingMask = [.flexibleWidth, .flexibleHeight]
    viewport.addSubview(self)
    clipsToBounds = true
    pan.maximumNumberOfTouches = 1
    pan.delegate = self
    // Recognize on the viewport so a drag may start on the terminal text.
    viewport.addGestureRecognizer(pan)
    panel.panGestureRecognizer.require(toFail: pan)

    dismiss.accessibilityIdentifier = "terminal.shortcuts.close"
    dismiss.accessibilityLabel = "收起快捷键"
    dismiss.addAction(UIAction { [weak self] _ in self?.settle(open: false) }, for: .touchUpInside)
    dismiss.isHidden = true
    dismiss.frame = bounds
    dismiss.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    addSubview(dismiss)

    // VoiceOver can activate this button directly, even with the shortcuts offscreen.
    reveal.accessibilityIdentifier = "terminal.shortcuts.open"
    reveal.accessibilityLabel = "展开终端快捷键"
    reveal.addAction(UIAction { [weak self] _ in self?.settle(open: true) }, for: .touchUpInside)
    addSubview(reveal)

    panel.accessibilityIdentifier = "terminal.shortcuts"
    panel.backgroundColor = Screen.surface.withAlphaComponent(0.97)
    panel.layer.cornerRadius = 16
    panel.layer.cornerCurve = .continuous
    panel.layer.maskedCorners = [.layerMinXMinYCorner, .layerMinXMaxYCorner]
    panel.layer.borderWidth = 0.5
    panel.layer.borderColor = UIColor.white.withAlphaComponent(0.18).cgColor
    panel.showsHorizontalScrollIndicator = false
    panel.indicatorStyle = .white
    panel.contentInsetAdjustmentBehavior = .never
    panel.isHidden = true
    addSubview(panel)

    keys.axis = .vertical
    keys.spacing = 6

    // 1. Session actions bar (Back / Reconnect / Upload) in one compact top row.
    var sessionButtons: [UIButton] = []
    if let leave {
      let back = makeActionTile(title: "返回", symbol: "chevron.backward", accent: accent)
      back.accessibilityLabel = "返回会话列表"
      back.accessibilityIdentifier = "terminal.leave"
      back.addAction(UIAction { _ in leave() }, for: .touchUpInside)
      sessionButtons.append(back)
    }
    if let reconnect {
      let button = makeActionTile(title: "重连", symbol: "arrow.clockwise", accent: accent)
      button.accessibilityLabel = "重新连接当前会话"
      button.accessibilityIdentifier = "terminal.reconnect"
      button.addAction(UIAction { [weak self] _ in
        self?.settle(open: false)
        reconnect()
      }, for: .touchUpInside)
      sessionButtons.append(button)
    }
    if let upload {
      let button = makeActionTile(title: "上传", symbol: "arrow.up.doc", accent: accent)
      button.accessibilityLabel = "上传文件"
      button.accessibilityIdentifier = "terminal.upload"
      button.addAction(UIAction { [weak self] _ in
        self?.settle(open: false)
        upload()
      }, for: .touchUpInside)
      readyButtons.append(button)
      sessionButtons.append(button)
    }
    if !sessionButtons.isEmpty {
      keys.addArrangedSubview(makeRow(sessionButtons, spacing: 5, height: 46))
      keys.addArrangedSubview(makeDivider())
    }

    // 2. Workflow quick prompts.
    let workflowItems = Self.quickInputs.filter { $0.group == .workflow }
    if !workflowItems.isEmpty {
      keys.addArrangedSubview(makeSectionHeader("快捷指令"))
      let group = makeVerticalGroup(spacing: 4)
      for item in workflowItems {
        let button = makeQuickPromptButton(item, accent: accent)
        readyButtons.append(button)
        group.addArrangedSubview(button)
      }
      keys.addArrangedSubview(group)
    }

    // 3. Git delivery actions (Commit / Commit & Push).
    let gitItems = Self.quickInputs.filter { $0.group == .git }
    if !gitItems.isEmpty {
      keys.addArrangedSubview(makeDivider())
      keys.addArrangedSubview(makeSectionHeader("GIT 交付"))
      let group = makeVerticalGroup(spacing: 4)
      for item in gitItems {
        let button = makeQuickPromptButton(item, accent: accent)
        readyButtons.append(button)
        group.addArrangedSubview(button)
      }
      keys.addArrangedSubview(group)
    }

    // 4. Slash commands in a compact 2-column row.
    let commandItems = Self.quickInputs.filter { $0.group == .command }
    if !commandItems.isEmpty {
      let commandButtons = commandItems.map { item -> UIButton in
        let button = makeSlashButton(item, accent: accent)
        readyButtons.append(button)
        return button
      }
      keys.addArrangedSubview(makeRow(commandButtons, spacing: 5, height: 34))
    }

    // 5. Compact 2-row terminal navigation cluster (PgUp / PgDn + ↑ / ↓ / ↵).
    // The keyboard row already has Esc, Tab, Ctrl-C and the arrows, while the
    // drawer keeps paging, vertical navigation and Return within one-thumb reach.
    keys.addArrangedSubview(makeDivider())
    keys.addArrangedSubview(makeSectionHeader("导航按键"))

    let pageUp = makeNavKeyButton(.pageUp, symbol: "chevron.up.2", accessibilityLabel: "向上翻页", accent: accent, emphasized: false, press: press)
    let pageDown = makeNavKeyButton(.pageDown, symbol: "chevron.down.2", accessibilityLabel: "向下翻页", accent: accent, emphasized: false, press: press)
    let up = makeNavKeyButton(.up, symbol: "chevron.up", accessibilityLabel: "方向上", accent: accent, emphasized: false, press: press)
    let down = makeNavKeyButton(.down, symbol: "chevron.down", accessibilityLabel: "方向下", accent: accent, emphasized: false, press: press)
    let enter = makeNavKeyButton(.enter, symbol: nil, accessibilityLabel: nil, accent: accent, emphasized: true, press: press)
    readyButtons.append(contentsOf: [pageUp, pageDown, up, down, enter])

    let navGroup = makeVerticalGroup(spacing: 5)
    navGroup.addArrangedSubview(makeRow([pageUp, pageDown], spacing: 5, height: 36))
    navGroup.addArrangedSubview(makeRow([up, down, enter], spacing: 5, height: 40))
    keys.addArrangedSubview(navGroup)

    setReady(false)
    panel.addSubview(keys)
    [panel, keys, reveal].forEach { $0.translatesAutoresizingMaskIntoConstraints = false }
    let fitContent = panel.heightAnchor.constraint(equalTo: panel.contentLayoutGuide.heightAnchor)
    fitContent.priority = .defaultHigh
    NSLayoutConstraint.activate([
      reveal.rightAnchor.constraint(equalTo: rightAnchor),
      reveal.centerYAnchor.constraint(equalTo: centerYAnchor),
      reveal.widthAnchor.constraint(equalToConstant: 12),
      reveal.heightAnchor.constraint(equalToConstant: 44),
      panel.rightAnchor.constraint(equalTo: rightAnchor),
      panel.centerYAnchor.constraint(equalTo: centerYAnchor),
      panel.widthAnchor.constraint(equalToConstant: 156),
      panel.heightAnchor.constraint(lessThanOrEqualTo: heightAnchor), fitContent,
      keys.widthAnchor.constraint(equalTo: panel.frameLayoutGuide.widthAnchor, constant: -16),
      keys.leftAnchor.constraint(equalTo: panel.contentLayoutGuide.leftAnchor, constant: 8),
      keys.rightAnchor.constraint(equalTo: panel.contentLayoutGuide.rightAnchor, constant: -8),
      keys.topAnchor.constraint(equalTo: panel.contentLayoutGuide.topAnchor, constant: 10),
      keys.bottomAnchor.constraint(equalTo: panel.contentLayoutGuide.bottomAnchor, constant: -10),
    ])
  }

  required init?(coder: NSCoder) { fatalError() }

  private func makeVerticalGroup(spacing: CGFloat) -> UIStackView {
    let stack = UIStackView()
    stack.axis = .vertical
    stack.spacing = spacing
    return stack
  }

  private func makeRow(_ views: [UIView], spacing: CGFloat, height: CGFloat) -> UIStackView {
    let row = UIStackView(arrangedSubviews: views)
    row.axis = .horizontal
    row.distribution = .fillEqually
    row.spacing = spacing
    row.heightAnchor.constraint(equalToConstant: height).isActive = true
    return row
  }

  private func makeDivider() -> UIView {
    let line = UIView()
    line.backgroundColor = UIColor.white.withAlphaComponent(0.10)
    line.heightAnchor.constraint(equalToConstant: 0.5).isActive = true
    return line
  }

  private func makeSectionHeader(_ text: String) -> UILabel {
    let label = UILabel()
    label.text = text
    label.font = .monospacedSystemFont(ofSize: 10, weight: .semibold)
    label.textColor = UIColor.white.withAlphaComponent(0.45)
    return label
  }

  private func makeActionTile(title: String, symbol: String, accent: UIColor) -> UIButton {
    var style = UIButton.Configuration.filled()
    style.baseBackgroundColor = UIColor.white.withAlphaComponent(0.08)
    style.baseForegroundColor = accent
    style.cornerStyle = .fixed
    style.background.cornerRadius = 10
    style.imagePlacement = .top
    style.imagePadding = 3
    style.contentInsets = .init(top: 5, leading: 2, bottom: 5, trailing: 2)
    style.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold))
    style.attributedTitle = AttributedString(title, attributes: AttributeContainer([
      .font: UIFont.systemFont(ofSize: 10, weight: .medium),
    ]))
    return UIButton(configuration: style)
  }

  private func makeQuickPromptButton(_ item: QuickInput, accent: UIColor) -> UIButton {
    var style = UIButton.Configuration.filled()
    style.baseBackgroundColor = item.emphasized
      ? accent.withAlphaComponent(0.18)
      : UIColor.white.withAlphaComponent(0.06)
    style.baseForegroundColor = item.emphasized ? accent : UIColor.white.withAlphaComponent(0.92)
    style.cornerStyle = .fixed
    style.background.cornerRadius = 9
    style.imagePadding = 7
    style.contentInsets = .init(top: 0, leading: 10, bottom: 0, trailing: 8)
    if let symbol = item.symbol {
      style.image = UIImage(
        systemName: symbol,
        withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
      )
    }
    style.attributedTitle = AttributedString(item.title, attributes: AttributeContainer([
      .font: UIFont.systemFont(ofSize: 12, weight: item.emphasized ? .semibold : .medium),
    ]))
    let button = UIButton(configuration: style)
    button.configurationUpdateHandler = { button in
      guard var config = button.configuration else { return }
      let dimmed = !button.isEnabled
      config.baseForegroundColor = item.emphasized
        ? accent.withAlphaComponent(dimmed ? 0.35 : 1)
        : UIColor.white.withAlphaComponent(dimmed ? 0.35 : 0.92)
      if item.symbol != nil {
        let iconColor = accent.withAlphaComponent(dimmed ? 0.35 : 0.95)
        config.imageColorTransformer = UIConfigurationColorTransformer { _ in iconColor }
      }
      button.configuration = config
    }
    button.contentHorizontalAlignment = .leading
    button.accessibilityIdentifier = item.identifier
    button.accessibilityLabel = "快捷输入 " + item.title
    button.addAction(UIAction { [weak self] _ in
      self?.onQuickInput?(item.phrase)
      self?.settle(open: false)
    }, for: .touchUpInside)
    button.heightAnchor.constraint(equalToConstant: 34).isActive = true
    return button
  }

  private func makeSlashButton(_ item: QuickInput, accent: UIColor) -> UIButton {
    var style = UIButton.Configuration.filled()
    style.baseBackgroundColor = UIColor.white.withAlphaComponent(0.06)
    style.baseForegroundColor = accent
    style.cornerStyle = .fixed
    style.background.cornerRadius = 9
    style.contentInsets = .init(top: 0, leading: 4, bottom: 0, trailing: 4)
    style.attributedTitle = AttributedString(item.title, attributes: AttributeContainer([
      .font: UIFont.monospacedSystemFont(ofSize: 11, weight: .medium),
    ]))
    let button = UIButton(configuration: style)
    button.accessibilityIdentifier = item.identifier
    button.accessibilityLabel = "快捷输入 " + item.title
    button.addAction(UIAction { [weak self] _ in
      self?.onQuickInput?(item.phrase)
      self?.settle(open: false)
    }, for: .touchUpInside)
    return button
  }

  private func makeNavKeyButton(
    _ key: TerminalKey,
    symbol: String?,
    accessibilityLabel: String?,
    accent: UIColor,
    emphasized: Bool,
    press: @escaping (String) -> Void
  ) -> UIButton {
    var style = UIButton.Configuration.filled()
    style.baseBackgroundColor = emphasized
      ? accent.withAlphaComponent(0.20)
      : UIColor.white.withAlphaComponent(0.07)
    style.baseForegroundColor = accent
    style.cornerStyle = .fixed
    style.background.cornerRadius = 9
    style.contentInsets = .init(top: 4, leading: 6, bottom: 4, trailing: 6)
    if let symbol {
      style.image = UIImage(
        systemName: symbol,
        withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
      )
    } else {
      style.attributedTitle = AttributedString(key.title, attributes: AttributeContainer([
        .font: UIFont.systemFont(ofSize: 15, weight: .semibold),
      ]))
    }
    let button = UIButton(configuration: style)
    button.accessibilityIdentifier = "terminal.key." + key.title
    if let accessibilityLabel { button.accessibilityLabel = accessibilityLabel }
    button.addAction(UIAction { _ in press(key.rawValue) }, for: .touchUpInside)
    return button
  }

  override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
    let hit = super.hitTest(point, with: event)
    if hit === reveal && !UIAccessibility.isVoiceOverRunning { return nil }
    return hit === self ? nil : hit
  }

  func setReady(_ ready: Bool) {
    for button in readyButtons {
      button.isEnabled = ready
    }
  }

  func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
    let point = touch.location(in: self)
    return isOpen ? panel.frame.contains(point) : point.x >= bounds.maxX - 22
  }

  override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
    guard gestureRecognizer === pan else { return super.gestureRecognizerShouldBegin(gestureRecognizer) }
    let velocity = pan.velocity(in: self)
    return abs(velocity.x) > abs(velocity.y) && (isOpen ? velocity.x > 0 : velocity.x < 0)
  }

  @objc private func drag(_ pan: UIPanGestureRecognizer) {
    let width = panel.bounds.width
    let dx = pan.translation(in: self).x
    switch pan.state {
    case .began, .changed:
      panel.isHidden = false
      let offset = min(width, max(0, (isOpen ? 0 : width) + dx))
      panel.transform = CGAffineTransform(translationX: offset, y: 0)
    case .ended:
      let projected = dx + pan.velocity(in: self).x * 0.12
      settle(open: isOpen ? projected < width / 2 : projected < -width / 2)
    case .cancelled, .failed: settle(open: isOpen)
    default: break
    }
  }

  private func settle(open: Bool) {
    let offscreen = CGAffineTransform(translationX: panel.bounds.width, y: 0)
    if panel.isHidden { panel.transform = offscreen }
    isOpen = open
    panel.isHidden = false
    dismiss.isHidden = !open
    reveal.isHidden = open
    accessibilityViewIsModal = open
    UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.18,
                   delay: 0, options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseOut]) {
      self.panel.transform = open ? .identity : offscreen
    } completion: { finished in
      guard finished, self.isOpen == open else { return }
      self.panel.isHidden = !open
      if UIAccessibility.isVoiceOverRunning {
        UIAccessibility.post(notification: .layoutChanged,
                             argument: open ? self.keys.arrangedSubviews.first : self.reveal)
      }
    }
  }

  override func accessibilityPerformEscape() -> Bool {
    guard isOpen else { return false }
    settle(open: false)
    return true
  }
}
