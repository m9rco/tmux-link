import XCTest
@testable import TmuxLink

@MainActor
final class WorkspaceExperienceTests: XCTestCase {
  func testSessionActivityUsesConsecutiveSamplesAndStopsAtAQuestion() async throws {
    let client = ClientProfile()
    var row = RemoteSession(id: 4, name: "Agent", managedInstance: "original-pane", activity: "observing", activitySample: "one")
    var fails = false
    let directory = SessionListModel { _ in
      if fails { throw URLError(.networkConnectionLost) }
      return [row]
    }
    _ = await directory.refresh(client)
    XCTAssertTrue(directory.indicators.isEmpty)
    XCTAssertEqual(directory.activityPollInterval, .seconds(4))
    row.activitySample = "two"
    _ = await directory.refresh(client, quietly: true)
    XCTAssertEqual(directory.indicators[row.id], .running)
    _ = await directory.refresh(client, quietly: true)
    XCTAssertNil(directory.indicators[row.id])
    row.activity = "running"
    _ = await directory.refresh(client, quietly: true)
    XCTAssertEqual(directory.indicators[row.id], .running)
    row.activity = "waiting"
    row.activitySample = "new prompt"
    _ = await directory.refresh(client, quietly: true)
    XCTAssertEqual(directory.indicators[row.id], .waiting)
    XCTAssertEqual(directory.activityPollInterval, .seconds(8))
    row.activity = "observing"
    _ = await directory.refresh(client, quietly: true)
    XCTAssertNil(directory.indicators[row.id])
    row.managedInstance = "different-pane"
    row.activitySample = "other"
    _ = await directory.refresh(client, quietly: true)
    XCTAssertNil(directory.indicators[row.id])
    directory.clearActivity()
    row.activitySample = "after resume"
    _ = await directory.refresh(client)
    XCTAssertNil(directory.indicators[row.id])
    fails = true
    _ = await directory.refresh(client, quietly: true)
    XCTAssertNil(directory.indicators[row.id])
    XCTAssertEqual(directory.activityPollInterval, .seconds(20))
    fails = false
    row.activitySample = "after failure"
    _ = await directory.refresh(client, quietly: true)
    XCTAssertNil(directory.indicators[row.id])
    row.activity = "idle"
    _ = await directory.refresh(client, quietly: true)
    XCTAssertNil(directory.indicators[row.id])
  }

  func testLegacyAndUnknownActivitiesDoNotPollAndBackgroundPollsDoNotOverlap() async throws {
    let payload = Data(#"[{"id":1,"name":"legacy"},{"id":2,"name":"future","activity":"unexpected"}]"#.utf8)
    let old = try JSONDecoder().decode([RemoteSession].self, from: payload)
    let client = ClientProfile()
    let started = expectation(description: "SSH fetch started")
    var suspended: CheckedContinuation<[RemoteSession], Never>?
    var calls = 0
    let directory = SessionListModel { _ in
      calls += 1
      return await withCheckedContinuation { suspended = $0; started.fulfill() }
    }
    let manual = Task { await directory.refresh(client) }
    await fulfillment(of: [started], timeout: 2)
    let skipped = await directory.refresh(client, quietly: true)
    XCTAssertNil(skipped)
    XCTAssertEqual(calls, 1)
    suspended?.resume(returning: old)
    _ = await manual.value
    XCTAssertEqual(directory.sessions.count, 2)
    XCTAssertTrue(directory.indicators.isEmpty)
    XCTAssertNil(directory.activityPollInterval)
  }

  func testDirectoryKeepsLastSuccessfulListAndRejectsLateResults() async throws {
    let client = ClientProfile()
    let input = [RemoteSession(id: 10, name: "10", directory: "/work/Router"),
                 RemoteSession(id: 2, name: "2", directory: "/work/app")]
    var request = 0
    let started = expectation(description: "first fetch suspended")
    var first: CheckedContinuation<[RemoteSession], Never>?
    let model = SessionListModel { _ in
      request += 1
      if request == 1 {
        return await withCheckedContinuation { first = $0; started.fulfill() }
      }
      if request == 2 { return input }
      throw URLError(.networkConnectionLost)
    }
    let late = Task { await model.refresh(client) }
    await fulfillment(of: [started], timeout: 2)
    _ = await model.refresh(client)
    first?.resume(returning: [])
    let ignored = await late.value
    XCTAssertNil(ignored)
    XCTAssertEqual(model.sessions.map(\.id), [2, 10])
    XCTAssertEqual(model.matching("ROUTER").map(\.id), [10])
    XCTAssertEqual(model.matching(" 2 ").map(\.id), [2])
    _ = await model.refresh(client)
    XCTAssertNotNil(model.failure)
    XCTAssertEqual(model.sessions.map(\.id), [2, 10])
    XCTAssertFalse(model.loading)
  }

  func testSessionListStatusReportsReadingReadyAndFailure() async throws {
    let client = ClientProfile()
    var fails = false
    let model = SessionListModel { _ in
      if fails { throw URLError(.networkConnectionLost) }
      return [RemoteSession(id: 1, name: "one")]
    }
    XCTAssertEqual(model.phase, .reading)
    _ = await model.refresh(client)
    XCTAssertEqual(model.phase, .ready)
    XCTAssertNotNil(model.lastSynced)
    XCTAssertNotNil(model.syncMilliseconds)
    fails = true
    _ = await model.refresh(client)
    XCTAssertEqual(model.phase, .failed)
    XCTAssertNil(model.syncMilliseconds)
    XCTAssertNotNil(model.lastSynced, "失败后仍保留上次成功的同步时间")
    XCTAssertEqual(model.sessions.count, 1)
    fails = false
    _ = await model.refresh(client)
    XCTAssertEqual(model.phase, .ready)
    XCTAssertNotNil(model.syncMilliseconds)
  }

  func testBackgroundCompletionWaitsForForegroundAndUsesOneModelCall() async throws {
    let suite = "background-advice-" + UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let client = ClientProfile()
    let target = ManagedSessionController.Target(clientID: client.id, sessionID: 1, name: "1", instance: "fixture")
    let claim = ManagedClaim(ticket: "0123456789abcdef", mode: .observe, style: .balanced,
                             request: .init(messages: [.init(role: "system", content: "Give a choice."),
                                                       .init(role: "user", content: "Which format?")], max_tokens: 128))
    let began = expectation(description: "model began in foreground")
    let ended = expectation(description: "background time ended")
    let delivered = expectation(description: "original ticket delivered")
    var finishModel: CheckedContinuation<Data, Never>?
    var claims = 0
    var submissions = 0
    var services = ManagedSessionController.Services()
    services.beginModelTime = { _ in .init(rawValue: 123) }
    services.endModelTime = { _ in ended.fulfill() }
    services.access = { AdvisorAccess(provider: .deepSeek, key: "fixture") }
    services.claim = { _, _, _ in claims += 1; return .init(enabled: true, claim: claim) }
    services.model = { _, _ in await withCheckedContinuation { finishModel = $0; began.fulfill() } }
    services.finish = { _, _, _, ticket, data in
      submissions += 1
      XCTAssertEqual(ticket, claim.ticket)
      XCTAssertEqual(data, Data("answer".utf8))
      delivered.fulfill()
    }
    let controller = ManagedSessionController(defaults: defaults, services: services)
    controller.updateClients([client])
    controller.enable(target)
    controller.setActive(true)
    await fulfillment(of: [began], timeout: 2)
    controller.leaveForeground()
    finishModel?.resume(returning: Data("answer".utf8))
    await fulfillment(of: [ended], timeout: 2)
    XCTAssertEqual(submissions, 0)
    controller.setActive(true)
    await fulfillment(of: [delivered], timeout: 2)
    controller.setActive(false)
    XCTAssertEqual(claims, 1)
    XCTAssertEqual(submissions, 1)
  }

  func testSystemExpiryCancelsInFlightAdviceAndEndsBackgroundTimeOnce() async throws {
    let suite = "advice-expiry-" + UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let client = ClientProfile()
    let target = ManagedSessionController.Target(clientID: client.id, sessionID: 1, name: "1", instance: "fixture")
    let claim = ManagedClaim(ticket: "0123456789abcdef", mode: .observe, style: .balanced,
                             request: .init(messages: [], max_tokens: 64))
    let started = expectation(description: "request started")
    let cancelled = expectation(description: "request cancelled")
    var expire: (@MainActor @Sendable () -> Void)?
    var ended = 0
    var services = ManagedSessionController.Services()
    services.beginModelTime = { expire = $0; return .init(rawValue: 321) }
    services.endModelTime = { _ in ended += 1 }
    services.access = { AdvisorAccess(provider: .deepSeek, key: "fixture") }
    services.claim = { _, _, _ in .init(enabled: true, claim: claim) }
    services.model = { _, _ in
      started.fulfill()
      defer { cancelled.fulfill() }
      try await Task.sleep(for: .seconds(30))
      return Data()
    }
    services.finish = { _, _, _, _, _ in XCTFail("Expired work was submitted") }
    let controller = ManagedSessionController(defaults: defaults, services: services)
    controller.updateClients([client])
    controller.enable(target)
    controller.setActive(true)
    await fulfillment(of: [started], timeout: 2)
    controller.leaveForeground()
    try XCTUnwrap(expire)()
    await fulfillment(of: [cancelled], timeout: 2)
    XCTAssertEqual(ended, 1)
  }

  func testRootControllerOwnsStatusBarVisibility() {
    let root = RootHostingController(rootView: Workspace())
    XCTAssertFalse(root.prefersStatusBarHidden)
    root.setStatusBarHidden(true)
    XCTAssertTrue(root.prefersStatusBarHidden)
    root.setStatusBarHidden(false)
    XCTAssertFalse(root.prefersStatusBarHidden)
  }

  func testDisplayPumpCoalescesBurstsPreservesBackpressureAndResumes() {
    let pump = TerminalDisplayPump(maxBufferedBytes: 16)
    // Idle path delivers immediately with zero coalescing delay.
    XCTAssertEqual(pump.enqueue(Data("first".utf8)), Data("first".utf8))
    // Consecutive bursts arriving while WebKit is busy coalesce into one batch.
    XCTAssertNil(pump.enqueue(Data("abc".utf8)))
    XCTAssertNil(pump.enqueue(Data("def".utf8)))
    XCTAssertEqual(pump.completeInFlight(), Data("abcdef".utf8))
    XCTAssertNil(pump.completeInFlight())

    // Pausing holds incoming data until resumed without dropping bytes.
    XCTAssertNil(pump.setPaused(true))
    XCTAssertNil(pump.enqueue(Data("held".utf8)))
    XCTAssertEqual(pump.setPaused(false), Data("held".utf8))
    XCTAssertNil(pump.completeInFlight())

    // Exceeding maxBufferedBytes blocks producer until completeInFlight drains.
    XCTAssertEqual(pump.enqueue(Data("0123456789".utf8)), Data("0123456789".utf8))
    XCTAssertNil(pump.enqueue(Data("abcdefghij".utf8))) // 10 bytes buffered
    let blocked = expectation(description: "overflow chunk unblocked after drain")
    DispatchQueue.global().async {
      _ = pump.enqueue(Data("0123456789".utf8)) // 10 + 10 > 16 -> waits
      blocked.fulfill()
    }
    XCTAssertEqual(pump.completeInFlight(), Data("abcdefghij".utf8))
    wait(for: [blocked], timeout: 2)
    XCTAssertEqual(pump.completeInFlight(), Data("0123456789".utf8))
    pump.cancel()
  }
}
