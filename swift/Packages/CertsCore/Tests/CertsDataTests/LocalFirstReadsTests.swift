import CertsCore
import Foundation
import Testing

@testable import CertsData

/// A server that accepts every request and never answers (bad internet, a dead proxy).
struct HangingRemote: CertsRemote {
  private func hang<T: Sendable>() async throws -> T {
    try await Task.sleep(for: .seconds(3600))
    throw RemoteError.offline
  }
  func fetchCertifications() async throws -> [Certification] { try await hang() }
  func fetchCourses() async throws -> [Course] { try await hang() }
  func upsert(_ certification: Certification) async throws { let _: Int = try await hang() }
  func upsert(_ course: Course) async throws { let _: Int = try await hang() }
  func softDelete(kind: EntityKind, id: String) async throws { let _: Int = try await hang() }
  func upload(path: String, data: Data, contentType: String) async throws { let _: Int = try await hang() }
  func removeFile(path: String) async throws { let _: Int = try await hang() }
  func download(path: String) async throws -> Data { try await hang() }
}

private let user = "u1"
private func stamp(_ n: Double) -> Date { Date(timeIntervalSince1970: 1_800_000_000 + n) }
private func cert(_ id: String, _ name: String = "AZ-900") -> Certification {
  Certification(
    id: id, name: name, provider: "Microsoft", earnDate: CertsJSON.parseDay("2024-01-01")!,
    createdAt: stamp(0), updatedAt: stamp(0))
}

private func tempRoot() -> URL {
  FileManager.default.temporaryDirectory.appendingPathComponent("certs-lf-\(UUID().uuidString)")
}

@Suite struct LocalFirstReadsTests {
  @Test func savedDataIsReadAtOnceWhileTheServerNeverAnswers() async throws {
    let root = tempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = LocalStore(root: root)
    await store.open(user: user)
    await store.update { s in
      s.saveCertification(cert("a", "Saved before"), now: stamp(1))
      return StateEffects()
    }
    // New launch: a fresh store and an engine whose server hangs
    let relaunched = LocalStore(root: root)
    let engine = SyncEngine(remote: HangingRemote(), store: relaunched, timeouts: SyncTimeouts(pull: .seconds(30)))
    let clock = ContinuousClock()
    let started = clock.now
    let opened = await relaunched.open(user: user)
    let sync = Task { await engine.sync() }  // pull is now stuck
    try await Task.sleep(for: .milliseconds(100))
    await engine.publish()
    let shown = await relaunched.snapshot()
    #expect(opened.certifications.map(\.name) == ["Saved before"])
    #expect(shown.certifications.map(\.name) == ["Saved before"])
    #expect(started.duration(to: clock.now) < .seconds(1))
    sync.cancel()
  }

  @Test func theFirstFrameCanReadTheSavedStateWithoutOpeningTheStore() async {
    let root = tempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = LocalStore(root: root)
    #expect(store.savedState(user: user) == nil)
    await store.open(user: user)
    await store.update { s in
      s.saveCertification(cert("a", "Saved"), now: stamp(1))
      return StateEffects()
    }
    let peeked = LocalStore(root: root).savedState(user: user)
    #expect(peeked?.certifications.map(\.name) == ["Saved"])
    #expect(peeked?.outbox.count == 1)
  }

  @Test func aServerThatNeverAnswersEndsTheSyncAsOfflineInsteadOfFreezingIt() async {
    let root = tempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = LocalStore(root: root)
    await store.open(user: user)
    let engine = SyncEngine(
      remote: HangingRemote(), store: store,
      timeouts: SyncTimeouts(pull: .milliseconds(200), write: .milliseconds(200), file: .milliseconds(200)))
    let clock = ContinuousClock()
    let started = clock.now
    await engine.sync()
    #expect(started.duration(to: clock.now) < .seconds(3))
    #expect(await engine.currentPhase() == .offline)
  }

  @Test func anEditIsSavedAtOnceAndStaysQueuedWhileTheServerHangs() async {
    let root = tempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = LocalStore(root: root)
    await store.open(user: user)
    let engine = SyncEngine(remote: HangingRemote(), store: store, timeouts: SyncTimeouts(pull: .seconds(30)))
    let sync = Task { await engine.sync() }
    try? await Task.sleep(for: .milliseconds(50))

    let clock = ContinuousClock()
    let started = clock.now
    let next = await store.update { s in
      s.saveCertification(cert("new", "Written during a hang"), now: stamp(5))
      return StateEffects()
    }
    #expect(started.duration(to: clock.now) < .seconds(1))
    #expect(next.certifications.map(\.name) == ["Written during a hang"])
    #expect(next.outbox.count == 1)
    sync.cancel()
  }

  @Test func queuedEditsAreSentOnceTheServerAnswersAgainAfterAHang() async {
    let root = tempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = LocalStore(root: root)
    await store.open(user: user)
    await store.update { s in
      s.saveCertification(cert("q", "Queued"), now: stamp(5))
      return StateEffects()
    }
    let hung = SyncEngine(
      remote: HangingRemote(), store: store,
      timeouts: SyncTimeouts(pull: .milliseconds(100), write: .milliseconds(100), file: .milliseconds(100)))
    await hung.sync()
    #expect(await store.snapshot().outbox.count == 1)

    let remote = FakeRemote()
    let healthy = SyncEngine(remote: remote, store: store)
    await healthy.sync()
    #expect(await store.snapshot().outbox.isEmpty)
    #expect(await remote.calls("upsert:cert:q").count == 1)
  }
}
