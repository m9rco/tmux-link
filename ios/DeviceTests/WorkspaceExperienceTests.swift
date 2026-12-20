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

  func testInsertCreatedSessionUpdatesListClearsFailureAndKeepsSortOrder() async throws {
    let client = ClientProfile()
    let model = SessionListModel { _ in throw URLError(.networkConnectionLost) }
    _ = await model.refresh(client)
    XCTAssertEqual(model.phase, .failed)

    model.insert(RemoteSession(id: 9, name: "zeta", directory: "/work/z"))
    XCTAssertEqual(model.phase, .ready)
    XCTAssertEqual(model.sessions.map(\.name), ["zeta"])

    model.insert(RemoteSession(id: 3, name: "alpha", directory: "/work/a"))
    XCTAssertEqual(model.sessions.map(\.name), ["alpha", "zeta"])

    model.insert(RemoteSession(id: 9, name: "beta", directory: "/work/b"))
    XCTAssertEqual(model.sessions.map(\.id), [3, 9])
    XCTAssertEqual(model.sessions.map(\.name), ["alpha", "beta"])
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
    XCTAssertNil(pump.completeInFlight())

    // Requeuing an in-flight batch on background preserves exact byte order.
    let deferred = pump.enqueue(Data("first-".utf8))
    XCTAssertEqual(deferred, Data("first-".utf8))
    XCTAssertNil(pump.setPaused(true))
    XCTAssertNil(pump.enqueue(Data("second".utf8)))
    pump.requeueInFlight(deferred!)
    XCTAssertEqual(pump.setPaused(false), Data("first-second".utf8))
    pump.cancel()
  }
}
