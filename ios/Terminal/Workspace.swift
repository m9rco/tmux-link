import CoreTransferable
import Darwin
import SwiftUI
import UniformTypeIdentifiers

struct ClientProfile: Codable, Hashable, Identifiable {
  var id = UUID()
  var name = ""
  var host = "center.example.com"
  var port: UInt16 = 443
  var route = ""
  var user = ""
  var pin = ""
  var requireMTLS: Bool?
  var importedIdentity: Bool?

  var relayHost: String {
    if host.contains("://") { return URLComponents(string: host)?.host?.lowercased() ?? "" }
    return host.lowercased()
  }

  var endpoint: String {
    guard !route.isEmpty else { return host }
    var url = URLComponents()
    url.scheme = "wss"
    url.host = host
    url.port = Int(port)
    url.path = "/tmux-link/" + route
    return url.string ?? ""
  }
  var valid: Bool {
    guard !name.isEmpty, !user.isEmpty, pin.hasPrefix("SHA256:"), port > 0, !host.isEmpty else {
      return false
    }
    // Preserve legacy explicit WebSocket URLs. Named routes use a host without a scheme.
    if host.hasPrefix("wss://") || host.hasPrefix("ws://") {
      return route.isEmpty && URLComponents(string: host)?.host != nil
    }
    return !host.contains(where: { $0.isWhitespace || "/?#@".contains($0) })
      && route.utf8.count <= 64
      && route.utf8.allSatisfy {
        (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45
          || $0 == 95
      }
  }
}

enum SessionDirectory {
  static func fetch(_ client: ClientProfile) async throws -> [RemoteSession] {
    try await TerminalTransport.list(client)
  }

  static func create(_ client: ClientProfile, name: String?, directory: String?) async throws -> RemoteSession {
    try await TerminalTransport.createSession(client, name: name, directory: directory)
  }
}

final class ProfileStore: ObservableObject {
  @Published private(set) var clients: [ClientProfile]
  private let defaults: UserDefaults
  init(_ defaults: UserDefaults = .standard) {
    self.defaults = defaults
    if let data = defaults.data(forKey: "clients.v1") {
      clients = (try? JSONDecoder().decode([ClientProfile].self, from: data)) ?? []
    } else if let pin = defaults.string(forKey: "内网 SSH 主机指纹 SHA256:…"),
      let user = defaults.string(forKey: "远程用户名") ?? defaults.string(forKey: "Linux 用户名")
    {
      let host = defaults.string(forKey: "公网中心地址") ?? "center.example.com"
      clients = [
        ClientProfile(
          name: user + " @ " + host, host: host,
          port: UInt16(defaults.string(forKey: "端口") ?? "") ?? 443, user: user, pin: pin)
      ]
      persist()
    } else {
      clients = []
    }
  }
  private func persist() { defaults.set(try? JSONEncoder().encode(clients), forKey: "clients.v1") }
  func save(_ client: ClientProfile) {
    if let i = clients.firstIndex(where: { $0.id == client.id }) {
      clients[i] = client
    } else {
      clients.append(client)
    }
    persist()
  }
  func remove(_ id: UUID) {
    RelayIdentity.remove(id)
    clients.removeAll { $0.id == id }
    persist()
  }
}

private let mint = Color(red: 0.47, green: 0.91, blue: 0.79)
private let ink = Color(red: 0.045, green: 0.08, blue: 0.10)
private let panel = Color(red: 0.08, green: 0.13, blue: 0.15)

final class WorkspaceActivity: ObservableObject {
  @Published var isActive = false
}

private enum SessionListAvailable: EnvironmentKey {
  static let defaultValue = true
}

private extension EnvironmentValues {
  var sessionListAvailable: Bool {
    get { self[SessionListAvailable.self] }
    set { self[SessionListAvailable.self] = newValue }
  }
}

final class EnrollmentStatus: ObservableObject {
  @Published var error: String?
}

struct PastedClientConfiguration: Transferable {
  let text: String

  static var transferRepresentation: some TransferRepresentation {
    ProxyRepresentation(importing: { (text: String) in Self(text: text) })
    ProxyRepresentation(importing: { (url: URL) in Self(text: url.absoluteString) })
  }
}

final class ClientImportLinks: ObservableObject {
  enum Request {
    case review(ClientProfile)
    case pair(HostPairing)
    case invalid(String)
  }

  @Published private(set) var requests: [Request] = []

  func open(_ url: URL) {
    guard url.scheme?.lowercased() == "tmuxlink" else { return }
    do {
      if url.host == "pair" { requests.append(.pair(try HostPairing.parse(url.absoluteString))) }
      else { requests.append(.review(try ClientTransfer.parse(url.absoluteString))) }
    } catch {
      requests.append(.invalid(error.localizedDescription))
    }
  }

  func takeNext() -> Request? {
    requests.isEmpty ? nil : requests.removeFirst()
  }
}

struct Workspace: View {
  @ObservedObject var enrollment = EnrollmentStatus()
  @ObservedObject var clientLinks = ClientImportLinks()
  @ObservedObject var activity = WorkspaceActivity()
  @StateObject private var store = ProfileStore()
  @State private var path: [ClientProfile] = []
  @State private var editor: ClientProfile?
  @State private var pairing: HostPairing?
  @State private var importedID: UUID?
  @State private var message: String?
  var body: some View {
    NavigationStack(path: $path) {
      clientList
        .scrollContentBackground(.hidden).background(ink).navigationTitle("Tmux Link")
        .toolbar {
          ToolbarItem(placement: .navigationBarTrailing) {
            Menu {
              Button(action: copyKey) { Label("复制手机 SSH 公钥", systemImage: "key") }
            } label: { Image(systemName: "ellipsis.circle") }
            .accessibilityLabel("工作区设置")
          }
        }
        .navigationDestination(for: ClientProfile.self) { Sessions(client: $0).id($0) }
    }
    .tint(mint).preferredColorScheme(.dark)
    .environment(\.sessionListAvailable, activity.isActive && editor == nil && pairing == nil && message == nil)
    .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
      RelayIdentity.clearCache()
      Identity.clearCache()
    }
    .onReceive(enrollment.$error) { if let error = $0 { message = error } }
    .task(id: clientLinks.requests.count) { reviewNextLink() }
    .onChange(of: message) { if $0 == nil { reviewNextLink() } }
    .sheet(
      item: $editor,
      onDismiss: {
        importedID = nil
        reviewNextLink()
      }
    ) { draft in
      ProfileEditor(client: draft) { client in
        store.save(client)
        if client.id == importedID { path = [client] }
      }
    }
    .sheet(item: $pairing, onDismiss: { reviewNextLink() }) { offer in
      HostPairingReview(pairing: offer) { client in
        store.save(client)
        path = [client]
      }
    }
    .alert(
      message ?? "",
      isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })
    ) { Button("好") {} }
  }

  private var clientList: some View {
    List {
      Section {
        ForEach(store.clients) { client in
          NavigationLink(value: client) { ClientRow(client: client) }
            .swipeActions(allowsFullSwipe: false) {
              Button("删除", role: .destructive) { store.remove(client.id) }
              Button("编辑") { editor = client }.tint(.blue)
            }
            .contextMenu {
              Button("编辑客户端") { editor = client }
              Button("复制客户端配置") { copyConfiguration(client) }
                .accessibilityIdentifier("clients.copy.configuration")
            }
        }
        Button {
          editor = ClientProfile()
        } label: {
          Label("添加客户端", systemImage: "plus")
        }
        LabeledContent("导入客户端配置") {
          PasteButton(payloadType: PastedClientConfiguration.self, onPaste: importConfiguration)
            .accessibilityLabel("粘贴导入客户端配置")
            .accessibilityIdentifier("clients.import.paste")
        }
      } header: {
        Text("客户端  ·  \(store.clients.count)").font(.caption.monospaced())
      }
      .listRowBackground(panel)
    }
  }

  private func importConfiguration(_ items: [PastedClientConfiguration]) {
    guard items.count == 1, let item = items.first else {
      message = "请每次粘贴一个客户端配置"
      return
    }
    do {
      if let url = URL(string: item.text.trimmingCharacters(in: .whitespacesAndNewlines)),
        url.scheme == "tmuxlink", url.host == "pair" {
        pairing = try HostPairing.parse(url.absoluteString)
      } else {
        review(try ClientTransfer.parse(item.text))
      }
    } catch {
      message = error.localizedDescription
    }
  }

  private func review(_ draft: ClientProfile) {
    importedID = draft.id
    editor = draft
  }

  private func reviewNextLink() {
    guard editor == nil, pairing == nil, message == nil, let request = clientLinks.takeNext() else { return }
    switch request {
    case .review(let draft): review(draft)
    case .pair(let offer): pairing = offer
    case .invalid(let error): message = error
    }
  }

  private func copyConfiguration(_ client: ClientProfile) {
    do {
      var share = client
      if RelayIdentity.requiresDeviceCertificate(client) { share.requireMTLS = true }
      UIPasteboard.general.string = try ClientTransfer.link(for: share)
      message = "客户端配置已复制"
    } catch { message = error.localizedDescription }
  }

  private func copyKey() {
    do {
      UIPasteboard.general.string = try Identity.publicLine()
      message = "SSH 公钥已复制"
    } catch { message = error.localizedDescription }
  }
}

private struct ClientRow: View {
  let client: ClientProfile
  private var address: String {
    let suffix = client.route.isEmpty ? "" : " / " + client.route
    return "\(client.user) · \(client.host)\(suffix)"
  }
  var body: some View {
    HStack(spacing: 14) {
      Image(systemName: "server.rack").font(.title2).foregroundStyle(mint)
      VStack(alignment: .leading, spacing: 5) {
        Text(client.name).font(.headline)
        Text(address).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(2)
      }
    }.padding(.vertical, 8)
  }
}

private struct ProfileEditor: View {
  @Environment(\.dismiss) var dismiss
  @State var client: ClientProfile
  @State private var pickingCertificate = false
  @State private var certificateFile: Data?
  @State private var passphrase = ""
  @State private var imported: RelayCredential?
  @State private var certificateError: String?
  @State private var port: String
  let save: (ClientProfile) -> Void
  init(client: ClientProfile, save: @escaping (ClientProfile) -> Void) {
    _client = State(initialValue: client)
    _port = State(initialValue: String(client.port))
    self.save = save
  }
  var body: some View {
    NavigationStack {
      Form {
        Section("客户端") {
          TextField("名称", text: $client.name)
          TextField("远程用户名", text: $client.user)
        }
        Section("中转入口") {
          TextField("服务器地址", text: $client.host).keyboardType(.URL)
          TextField("端口", text: $port).keyboardType(.numberPad)
          TextField("客户端路由（默认留空）", text: $client.route)
        }
        Section("设备认证") {
          Toggle(
            "要求 mTLS",
            isOn: Binding(
              get: { client.requireMTLS == true },
              set: { client.requireMTLS = $0 }))
          Button(client.importedIdentity == true ? "更换客户端证书" : "导入客户端证书 (.p12)") {
            pickingCertificate = true
          }
          if client.importedIdentity == true {
            Button("移除导入的证书", role: .destructive) {
              client.importedIdentity = nil
              imported = nil
            }
          }
        }
        Section("内网 SSH 主机指纹") {
          TextField("SHA256:…", text: $client.pin, axis: .vertical).font(.body.monospaced())
        }
      }.textInputAutocapitalization(.never).autocorrectionDisabled()
        .navigationTitle("客户端配置").navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
          ToolbarItem(placement: .confirmationAction) {
            Button("保存") {
              guard let value = UInt16(port) else { return }
              client.port = value
              do {
                if let imported {
                  guard imported.host == client.relayHost else {
                    throw RelayError("服务器地址已更改，请重新导入证书")
                  }
                  try RelayIdentity.save(imported, for: client.id)
                } else if client.importedIdentity != true {
                  RelayIdentity.remove(client.id)
                }
                save(client)
                dismiss()
              } catch { certificateError = error.localizedDescription }
            }.disabled(!client.valid || (UInt16(port) ?? 0) == 0)
          }
        }
    }.preferredColorScheme(.dark).tint(mint)
      .fileImporter(
        isPresented: $pickingCertificate,
        allowedContentTypes: [
          UTType(filenameExtension: "p12") ?? .data,
          UTType(filenameExtension: "pfx") ?? .data,
        ]
      ) { result in
        do {
          let url = try result.get()
          let scoped = url.startAccessingSecurityScopedResource()
          defer { if scoped { url.stopAccessingSecurityScopedResource() } }
          certificateFile = try RelayIdentity.limitedFile(url)
        } catch { certificateError = error.localizedDescription }
      }
      .alert("证书密码", isPresented: Binding(get: { certificateFile != nil }, set: { _ in })) {
        SecureField("PKCS#12 密码", text: $passphrase)
        Button("取消", role: .cancel) {
          certificateFile = nil
          passphrase = ""
        }
        Button("导入") {
          defer {
            certificateFile = nil
            passphrase = ""
          }
          guard let file = certificateFile else { return }
          do {
            imported = try RelayCredential.importPKCS12(
              file, password: passphrase, host: client.relayHost)
            client.importedIdentity = true
            client.requireMTLS = true
          } catch { certificateError = error.localizedDescription }
        }
      }
      .alert(
        certificateError ?? "",
        isPresented: Binding(
          get: { certificateError != nil },
          set: { if !$0 { certificateError = nil } })
      ) { Button("好") {} }
  }
}

@MainActor
final class SessionListModel: ObservableObject {
  enum Activity: Equatable {
    case running, waiting
    var title: String { self == .running ? "正在处理或输出" : "正在等待输入" }
  }
  private struct Sample {
    let instance: String
    let value: String
  }
  enum Phase: Equatable { case reading, ready, failed }
  @Published private(set) var sessions: [RemoteSession] = []
  @Published private(set) var indicators: [Int64: Activity] = [:]
  @Published private(set) var failure: String?
  @Published private(set) var loading = true
  @Published private(set) var lastSynced: Date?
  @Published private(set) var syncMilliseconds: UInt32?
  private var revision = 0
  private var fetching = false
  private var samples: [Int64: Sample] = [:]
  private let fetch: (ClientProfile) async throws -> [RemoteSession]

  init(fetch: @escaping (ClientProfile) async throws -> [RemoteSession] = SessionDirectory.fetch) {
    self.fetch = fetch
  }

  var phase: Phase {
    if failure != nil { return .failed }
    return loading ? .reading : .ready
  }

  func refresh(_ client: ClientProfile, quietly: Bool = false) async -> [RemoteSession]? {
    if quietly && fetching { return nil }
    revision &+= 1
    let request = revision
    let started = ContinuousClock.now
    fetching = true
    if !quietly && !loading { loading = true }
    defer {
      if request == revision {
        fetching = false
        if loading { loading = false }
      }
    }
    do {
      let items: [RemoteSession]
      do {
        items = try await fetch(client)
      } catch {
        guard !quietly, sessions.isEmpty, request == revision, !Task.isCancelled,
              Self.shouldAutoRetry(error) else { throw error }
        try await Task.sleep(for: .milliseconds(700))
        guard request == revision, !Task.isCancelled else { return nil }
        items = try await fetch(client)
      }
      guard request == revision, !Task.isCancelled else { return nil }
      recordActivity(items)
      // Samples are transient. Publishing a new list for every changing token
      // would redraw rows even while their visible running state stays the same.
      var sorted = items.map { item -> RemoteSession in
        var row = item
        row.activitySample = nil
        return row
      }
      sorted.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
      if sessions != sorted { sessions = sorted }
      if failure != nil { failure = nil }
      lastSynced = Date()
      syncMilliseconds = Self.milliseconds(since: started)
      return sessions
    } catch {
      if request == revision, !Task.isCancelled {
        clearActivity()
        failure = error.localizedDescription
        syncMilliseconds = nil
      }
      return nil
    }
  }

  static func milliseconds(since started: ContinuousClock.Instant) -> UInt32 {
    let (seconds, attoseconds) = started.duration(to: .now).components
    let value = seconds * 1_000 + attoseconds / 1_000_000_000_000_000
    return UInt32(clamping: max(0, value))
  }

  private static func shouldAutoRetry(_ error: Error) -> Bool {
    if error is CancellationError { return false }
    let text = error.localizedDescription.lowercased()
    for permanent in ["rejected", "fingerprint", "host key", "证书", "私钥", "公钥", "无效"] {
      if text.contains(permanent) { return false }
    }
    return true
  }

  func clearActivity() {
    samples.removeAll()
    if !indicators.isEmpty { indicators = [:] }
  }

  private func recordActivity(_ sessions: [RemoteSession]) {
    var observed: [Int64: Sample] = [:]
    var next: [Int64: Activity] = [:]
    for session in sessions {
      switch session.activitySignal {
      case .running: next[session.id] = .running
      case .waiting: next[session.id] = .waiting
      case .observing:
        guard let instance = session.managedInstance, !instance.isEmpty,
              let sample = session.activitySample, !sample.isEmpty else { continue }
        observed[session.id] = Sample(instance: instance, value: sample)
        if let previous = samples[session.id], previous.instance == instance, previous.value != sample {
          next[session.id] = .running
        }
      case .idle, nil: break
      }
    }
    samples = observed
    if indicators != next { indicators = next }
  }

  var activityPollInterval: Duration? {
    guard sessions.contains(where: { $0.activitySignal != nil })
    else { return nil }
    if failure != nil { return .seconds(20) }
    return sessions.contains(where: { $0.activitySignal == .observing || $0.activitySignal == .running }) ? .seconds(4) : .seconds(8)
  }

  func insert(_ session: RemoteSession) {
    var row = session
    row.activitySample = nil
    var next = sessions.filter { $0.id != row.id }
    next.append(row)
    next.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    sessions = next
    if failure != nil { failure = nil }
    lastSynced = Date()
  }

  func matching(_ query: String) -> [RemoteSession] {
    let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !term.isEmpty else { return sessions }
    return sessions.filter {
      $0.name.localizedCaseInsensitiveContains(term) || $0.directory?.localizedCaseInsensitiveContains(term) == true
    }
  }
}

private struct Sessions: View {
  @Environment(\.sessionListAvailable) private var workspaceAvailable
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  let client: ClientProfile
  @StateObject private var directory = SessionListModel()
  @State private var onScreen = false
  @State private var creatingSession = false
  @State private var createdSession: RemoteSession?

  private var observing: Bool {
    onScreen && workspaceAvailable
  }
  private var retrying: Bool { observing && directory.failure != nil }
  private var recentDirectories: [String] {
    var seen = Set<String>()
    var out: [String] = []
    for session in directory.sessions {
      guard let dir = session.directory?.trimmingCharacters(in: .whitespacesAndNewlines),
            !dir.isEmpty, seen.insert(dir).inserted else { continue }
      out.append(dir)
      if out.count >= 6 { break }
    }
    return out
  }

  var body: some View {
    List {
      Section {
        if directory.loading && directory.sessions.isEmpty {
          ProgressView("正在读取会话…")
        } else if directory.sessions.isEmpty {
          if let reason = directory.failure {
            VStack(alignment: .leading, spacing: 6) {
              Text("会话列表暂时读取失败").font(.subheadline.weight(.medium))
              Text(reason).font(.caption).foregroundStyle(.secondary).lineLimit(3)
            }.padding(.vertical, 4)
            Button {
              Task { await refresh() }
            } label: {
              Label("重试读取会话", systemImage: "arrow.clockwise")
            }
            NavigationLink("打开兼容终端") { TerminalView(client: client, session: nil) }
          } else {
            Text("暂无会话").foregroundStyle(.secondary)
            Button {
              creatingSession = true
            } label: {
              Label("新建 tmux 会话", systemImage: "plus")
            }
            .accessibilityIdentifier("sessions.create.empty")
          }
        }
        ForEach(directory.sessions) { session in
          let activity = observing ? directory.indicators[session.id] : nil
          NavigationLink {
            TerminalView(client: client, session: session)
          } label: {
            Label {
              VStack(alignment: .leading, spacing: 4) {
                Text(session.name).font(.body.monospaced())
                if let directory = session.directory, !directory.isEmpty {
                  Text(directory).font(.caption.monospaced()).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                }
              }.padding(.vertical, 7)
            } icon: {
              Group {
                if activity == .running && !reduceMotion {
                  ProgressView().progressViewStyle(.circular).controlSize(.small).tint(mint)
                } else {
                  Image(systemName: activity == .running ? "hourglass" : activity == .waiting ? "text.bubble" : "rectangle.split.2x1")
                    .foregroundStyle(activity == .waiting ? Color.secondary : mint)
                }
              }.frame(width: 22, height: 22).accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
          }.buttonStyle(.plain).accessibilityValue(activity?.title ?? "").contextMenu {
            Button("复制会话名称") { UIPasteboard.general.string = session.name }
            if let directory = session.directory, !directory.isEmpty {
              Button("复制工作目录") { UIPasteboard.general.string = directory }
            }
          }
        }
      } header: {
        Text("tmux 会话").font(.caption.monospaced())
      }.listRowBackground(panel)
    }.scrollContentBackground(.hidden).background(ink).navigationTitle(client.name)
      .navigationBarTitleDisplayMode(.inline)
      .refreshable { await refresh() }
      .toolbar {
        ToolbarItemGroup(placement: .navigationBarTrailing) {
          Button { creatingSession = true } label: {
            Image(systemName: "plus")
          }
          .accessibilityLabel("新建会话")
          .accessibilityIdentifier("sessions.create")
          Button { Task { await refresh() } } label: {
            Image(systemName: "arrow.clockwise")
          }.disabled(directory.loading).accessibilityLabel("刷新会话")
        }
      }
      .sheet(isPresented: $creatingSession) {
        NewSessionSheet(client: client, recentDirectories: recentDirectories) { created, openNow in
          directory.insert(created)
          if openNow {
            createdSession = created
          }
        }
      }
      .navigationDestination(
        isPresented: Binding(
          get: { createdSession != nil },
          set: { if !$0 { createdSession = nil } }
        )
      ) {
        if let created = createdSession {
          TerminalView(client: client, session: created)
        }
      }
      .onAppear { onScreen = true }
      .onDisappear { onScreen = false }
      .task(id: observing) {
        directory.clearActivity()
        if observing { await refresh() }
      }
      // Retry quietly only after an error; avoid aggressive background list polling
      // that competes with terminal connections for host standby tunnels.
      .task(id: retrying) {
        guard retrying else { return }
        while !Task.isCancelled {
          do { try await Task.sleep(for: .seconds(5)) } catch { return }
          guard !Task.isCancelled, directory.failure != nil else { return }
          await refresh(quietly: true)
        }
      }
      .onReceive(NotificationCenter.default.publisher(for: .tmuxLinkNetworkPathChanged)) { note in
        guard observing, directory.failure != nil,
              (note.userInfo?["satisfied"] as? Bool) == true else { return }
        Task { await refresh(quietly: true) }
      }
  }

  @MainActor private func refresh(quietly: Bool = false) async {
    _ = await directory.refresh(client, quietly: quietly)
  }
}

private struct NewSessionSheet: View {
  @Environment(\.dismiss) private var dismiss
  let client: ClientProfile
  let recentDirectories: [String]
  let onCreated: (RemoteSession, Bool) -> Void

  @State private var name = ""
  @State private var directory = ""
  @State private var openImmediately = true
  @State private var submitting = false
  @State private var errorMessage: String?

  var body: some View {
    NavigationStack {
      Form {
        Section {
          TextField("会话名称（留空自动编号）", text: $name)
            .font(.body.monospaced())
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .disabled(submitting)
          TextField("工作目录（留空使用主目录，如 ~/work）", text: $directory)
            .font(.body.monospaced())
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .disabled(submitting)
          Toggle("创建后立即打开终端", isOn: $openImmediately)
            .disabled(submitting)
        } header: {
          Text("新建 tmux 会话")
        } footer: {
          Text("会话名称不能包含 : 或 .；留空时由 tmux 自动分配编号。")
        }

        if !recentDirectories.isEmpty {
          Section("快速选择已有目录") {
            ForEach(recentDirectories, id: \.self) { dir in
              Button {
                directory = dir
                errorMessage = nil
              } label: {
                HStack(spacing: 8) {
                  Image(systemName: directory == dir ? "checkmark.circle.fill" : "folder")
                    .foregroundStyle(directory == dir ? mint : .secondary)
                  Text(dir)
                    .font(.caption.monospaced())
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                }
              }
              .disabled(submitting)
            }
          }
        }

        if let errorMessage {
          Section {
            Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
              .font(.footnote)
              .foregroundStyle(.orange)
          }
        }
      }
      .navigationTitle("新建会话")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("取消") { dismiss() }
            .disabled(submitting)
        }
        ToolbarItem(placement: .confirmationAction) {
          if submitting {
            ProgressView()
          } else {
            Button("创建") {
              Task { await submit() }
            }
            .fontWeight(.semibold)
            .accessibilityIdentifier("sessions.create.confirm")
          }
        }
      }
    }
    .preferredColorScheme(.dark)
    .tint(mint)
    .interactiveDismissDisabled(submitting)
  }

  @MainActor
  private func submit() async {
    errorMessage = nil
    let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedDirectory = directory.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmedName.isEmpty {
      if trimmedName.utf8.count > 64 || trimmedName.contains(":") || trimmedName.contains(".")
        || trimmedName.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
      {
        errorMessage = "会话名称无效（不能包含 :、. 或控制字符，且不超过 64 字节）。"
        return
      }
    }
    submitting = true
    defer { submitting = false }
    do {
      let created = try await SessionDirectory.create(
        client,
        name: trimmedName.isEmpty ? nil : trimmedName,
        directory: trimmedDirectory.isEmpty ? nil : trimmedDirectory
      )
      dismiss()
      onCreated(created, openImmediately)
    } catch is CancellationError {
      return
    } catch {
      errorMessage = error.localizedDescription
    }
  }
}

@MainActor
final class TerminalNavigationStatus: ObservableObject {
  @Published private(set) var reading: TerminalActivityState?

  func update(_ reading: TerminalActivityState?) {
    if self.reading != reading { self.reading = reading }
  }
}

struct TerminalView: View {
  let client: ClientProfile
  let session: RemoteSession?
  @StateObject private var status: TerminalNavigationStatus
  @State private var detail: String?
  @Environment(\.dismiss) private var dismiss

  init(client: ClientProfile, session: RemoteSession?, status: TerminalNavigationStatus? = nil) {
    self.client = client
    self.session = session
    _status = StateObject(wrappedValue: status ?? TerminalNavigationStatus())
  }

  var body: some View {
    GeometryReader { geometry in
      let top = geometry.safeAreaInsets.top
      let inCutout = UIDevice.current.userInterfaceIdiom == .phone && top >= 44
      let cornerInset = inCutout ? top / 2 : 0
      TerminalController(client: client, session: session, status: status, leave: { dismiss() })
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .top) {
          Text(session?.name ?? client.name)
            .font(.caption.weight(.semibold)).lineLimit(1).truncationMode(.middle)
            .frame(maxWidth: inCutout ? geometry.size.width * 0.20 : max(0, geometry.size.width - 160),
                   alignment: inCutout ? .leading : .center)
            .padding(.horizontal, 12).frame(maxWidth: .infinity, alignment: inCutout ? .leading : .center)
            .padding(.horizontal, cornerInset).padding(.top, 1)
            .allowsHitTesting(false)
            .accessibilityAddTraits(.isHeader)
        }
        .overlay {
          if let reading = status.reading {
            TerminalStatusOverlay(reading: reading, value: accessibilityValue(reading)) {
              var lines = [reading.phase.title]
              if reading.phase == .ready {
                lines.append(reading.mtls ? "mTLS · SSH" : "SSH")
                lines.append("RTT " + reading.latencyText)
              }
              detail = lines.joined(separator: "\n")
            }
          }
        }
        .ignoresSafeArea(.container, edges: .vertical)
    }
      .ignoresSafeArea(.keyboard, edges: .bottom)
      .background(Color(uiColor: Screen.surface).ignoresSafeArea())
      .toolbar(.hidden, for: .navigationBar)
      .persistentSystemOverlays(.hidden)
      .alert(
        "连接状态",
        isPresented: Binding(
          get: { detail != nil }, set: { if !$0 { detail = nil } })
      ) {
        Button("好") {}
      } message: {
        Text(detail ?? "")
      }
  }

  private func accessibilityValue(_ reading: TerminalActivityState) -> String {
    guard reading.phase == .ready else { return reading.phase.title }
    let description: String
    if reading.timedOut {
      description = "延迟测量超时"
    } else if let ms = reading.milliseconds {
      description = "会话往返延迟 " + String(ms) + " 毫秒"
    } else {
      description = "正在测量会话往返延迟"
    }
    return reading.phase.title + "，" + description
  }
}

// Keep the control above the terminal while letting all touches outside its bounds reach WebKit.
private struct TerminalStatusOverlay: UIViewRepresentable {
  let reading: TerminalActivityState
  let value: String
  let showDetails: () -> Void

  func makeUIView(context: Context) -> TerminalStatusControls { TerminalStatusControls() }

  func updateUIView(_ view: TerminalStatusControls, context: Context) {
    view.showDetails = showDetails
    view.update(reading, accessibilityValue: value)
  }
}

final class TerminalStatusControls: UIView {
  let button = UIButton(type: .system)
  var showDetails: (() -> Void)?

  override init(frame: CGRect) {
    super.init(frame: frame)
    button.accessibilityIdentifier = "terminal.status.details"
    button.accessibilityLabel = "连接详情"
    button.addTarget(self, action: #selector(open), for: .touchUpInside)
    addSubview(button)
  }

  required init?(coder: NSCoder) { nil }

  @objc private func open() { showDetails?() }

  func update(_ reading: TerminalActivityState, accessibilityValue: String) {
    var config = UIButton.Configuration.plain()
    config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4)
    config.baseForegroundColor = .secondaryLabel
    config.title = reading.phase == .ready ? reading.latencyText : reading.phase.title
    config.titleLineBreakMode = .byTruncatingTail
    config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
      var result = incoming
      result.font = UIFont.monospacedDigitSystemFont(
        ofSize: UIFont.preferredFont(forTextStyle: .caption1).pointSize, weight: .regular)
      return result
    }
    let tint: UIColor = reading.phase == .ready && !reading.timedOut ? .systemMint : .systemOrange
    config.image = UIImage(systemName: "circle.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 6))?
      .withTintColor(tint, renderingMode: .alwaysOriginal)
    config.imagePadding = 4
    button.configuration = config
    button.accessibilityValue = accessibilityValue
    setNeedsLayout()
  }

  override func safeAreaInsetsDidChange() {
    super.safeAreaInsetsDidChange()
    setNeedsLayout()
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    // The SwiftUI navigation container may consume the top safe area. Position the touch
    // target using the window inset expressed in the overlay's own coordinate space.
    let top = window.map { convert(CGPoint(x: 0, y: $0.safeAreaInsets.top), from: $0).y - bounds.minY }
      ?? safeAreaInsets.top
    let available = bounds.inset(by: UIEdgeInsets(top: 0, left: safeAreaInsets.left,
                                                 bottom: 0, right: safeAreaInsets.right))
    button.frame = Self.buttonFrame(in: available, topInset: max(0, top),
                                    isPhone: traitCollection.userInterfaceIdiom == .phone,
                                    island: IslandHardware.supportedDevice, width: button.intrinsicContentSize.width)
  }

  static func buttonFrame(in bounds: CGRect, topInset: CGFloat, isPhone: Bool,
                          island: Bool, width: CGFloat) -> CGRect {
    let alongside = isPhone && island && bounds.width < bounds.height
    let top = alongside ? max(44, topInset) : topInset
    let corner = isPhone && top >= 44 ? top / 2 : 0
    let right = bounds.maxX - corner
    let left = alongside ? bounds.midX + max(64, top + 4) : bounds.minX
    let w = min(max(44, width), max(0, right - left))
    return CGRect(x: alongside ? left : right - w, y: bounds.minY + (alongside ? (top - 44) / 2 : 1),
                  width: w, height: 44)
  }

  override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
    button.frame.contains(point)
  }
}

private struct TerminalController: UIViewControllerRepresentable {
  let client: ClientProfile
  let session: RemoteSession?
  let status: TerminalNavigationStatus
  let leave: () -> Void
  func makeUIViewController(context: Context) -> Screen {
    Screen(client: client, session: session, navigationStatus: status, leave: leave)
  }
  func updateUIViewController(_ controller: Screen, context: Context) {}
  static func dismantleUIViewController(_ controller: Screen, coordinator: ()) { controller.stop() }
}
