import CertsCore
import Foundation
import Testing

@testable import CertsData

// MARK: A server that can go offline, refuse things, or change behind the app's back

actor FakeRemote: CertsRemote {
  var certs: [String: Certification] = [:]
  var courses: [String: Course] = [:]
  var files: [String: Data] = [:]
  var log: [String] = []
  var down: RemoteError?
  var rejectUpsert: [String: RemoteError] = [:]
  var beforeUpsert: (@Sendable (String) async -> Void)?
  var downloadCount = 0

  func setDown(_ error: RemoteError?) { down = error }
  func reject(_ id: String, _ error: RemoteError?) { rejectUpsert[id] = error }
  func put(_ cert: Certification) { certs[cert.id] = cert }
  func put(_ course: Course) { courses[course.id] = course }
  func put(file path: String, _ data: Data) { files[path] = data }
  func hook(_ body: (@Sendable (String) async -> Void)?) { beforeUpsert = body }
  func calls(_ prefix: String) -> [String] { log.filter { $0.hasPrefix(prefix) } }

  private func check() throws { if let down { throw down } }

  func fetchCertifications() async throws -> [Certification] {
    try check()
    log.append("fetch:certs")
    return certs.values.sorted { $0.id < $1.id }
  }
  func fetchCourses() async throws -> [Course] {
    try check()
    log.append("fetch:courses")
    return courses.values.sorted { $0.id < $1.id }
  }
  func upsert(_ certification: Certification) async throws {
    try check()
    await beforeUpsert?(certification.id)
    if let error = rejectUpsert[certification.id] { throw error }
    log.append("upsert:cert:\(certification.id)")
    certs[certification.id] = certification
  }
  func upsert(_ course: Course) async throws {
    try check()
    if let error = rejectUpsert[course.id] { throw error }
    log.append("upsert:course:\(course.id)")
    courses[course.id] = course
  }
  func softDelete(kind: EntityKind, id: String) async throws {
    try check()
    log.append("delete:\(kind.rawValue):\(id)")
    if kind == .certification { certs[id] = nil } else { courses[id] = nil }
  }
  func upload(path: String, data: Data, contentType: String) async throws {
    try check()
    log.append("upload:\(path)")
    files[path] = data
  }
  func removeFile(path: String) async throws {
    try check()
    log.append("remove:\(path)")
    files[path] = nil
  }
  func download(path: String) async throws -> Data {
    try check()
    downloadCount += 1
    guard let data = files[path] else { throw RemoteError.rejected("Object not found") }
    return data
  }
}

// MARK: Helpers

private let user = "u1"
private func day(_ text: String) -> Date { CertsJSON.parseDay(text)! }
private func stamp(_ n: Double) -> Date { Date(timeIntervalSince1970: 1_800_000_000 + n) }

private func cert(_ id: String, _ name: String = "AZ-900", updated: Double = 0, pdf: String? = nil) -> Certification {
  Certification(
    id: id, name: name, provider: "Microsoft", earnDate: day("2024-01-01"), pdfPath: pdf,
    createdAt: stamp(0), updatedAt: stamp(updated))
}

private func course(_ id: String, _ name: String = "Go", updated: Double = 0, file: String? = nil) -> Course {
  Course(
    id: id, name: name, provider: "Udemy", earnDate: day("2024-01-01"), hours: 3, filePath: file,
    createdAt: stamp(0), updatedAt: stamp(updated))
}

private struct Rig {
  let engine: SyncEngine
  let store: LocalStore
  let remote: FakeRemote
  let root: URL

  init() async {
    root = FileManager.default.temporaryDirectory.appendingPathComponent("certs-sync-\(UUID().uuidString)")
    store = LocalStore(root: root)
    remote = FakeRemote()
    engine = SyncEngine(remote: remote, store: store)
    await store.open(user: user)
  }

  func state() async -> LocalState { await store.snapshot() }
  func cleanup() { try? FileManager.default.removeItem(at: root) }
}

@Suite struct SyncEngineTests {
  @Test func firstLaunchDownloadsEverything() async {
    let rig = await Rig()
    defer { rig.cleanup() }
    await rig.remote.put(cert("a"))
    await rig.remote.put(cert("b"))
    await rig.remote.put(course("c"))
    await rig.engine.sync()
    let s = await rig.state()
    #expect(s.certifications.count == 2 && s.courses.count == 1)
    #expect(s.lastSyncAt != nil && s.outbox.isEmpty)
    #expect(await rig.engine.currentPhase() == .idle)
  }

  @Test func everythingKeepsWorkingOfflineAndSyncsWhenTheNetworkReturns() async {
    let rig = await Rig()
    defer { rig.cleanup() }
    await rig.remote.put(cert("old"))
    await rig.engine.sync()

    // The network goes away. The user adds, edits and deletes.
    await rig.remote.setDown(.offline)
    await rig.store.update { s in
      s.saveCertification(cert("new", "Added offline"), now: stamp(10))
      s.saveCourse(course("c1", "Course offline"), now: stamp(11))
      var changed = cert("old", "Renamed offline")
      changed.price = 12
      s.saveCertification(changed, now: stamp(12))
      return StateEffects()
    }
    var s = await rig.state()
    #expect(s.certifications.map(\.name).sorted() == ["Added offline", "Renamed offline"])
    #expect(s.outbox.count == 3 && s.pendingCount == 3)

    await rig.engine.sync()
    #expect(await rig.engine.currentPhase() == .offline)
    s = await rig.state()
    #expect(s.outbox.count == 3 && s.failedCount == 0)  // nothing lost, nothing marked as failed
    #expect(await rig.remote.certs["new"] == nil)

    // The network comes back
    await rig.remote.setDown(nil)
    await rig.engine.sync()
    #expect(await rig.engine.currentPhase() == .idle)
    s = await rig.state()
    #expect(s.outbox.isEmpty)
    #expect(await rig.remote.certs["new"]?.name == "Added offline")
    #expect(await rig.remote.certs["old"]?.name == "Renamed offline")
    #expect(await rig.remote.courses["c1"]?.name == "Course offline")
  }

  @Test func severalEditsToOneRecordAreSentAsOne() async {
    let rig = await Rig()
    defer { rig.cleanup() }
    await rig.store.update { s in
      s.saveCertification(cert("a", "v1"), now: stamp(1))
      s.saveCertification(cert("a", "v2"), now: stamp(2))
      s.saveCertification(cert("a", "v3"), now: stamp(3))
      return StateEffects()
    }
    await rig.engine.sync()
    #expect(await rig.remote.calls("upsert:cert:a").count == 1)
    #expect(await rig.remote.certs["a"]?.name == "v3")
  }

  @Test func addingThenDeletingBeforeSyncNeverTouchesTheServer() async {
    let rig = await Rig()
    defer { rig.cleanup() }
    await rig.store.update { s in
      s.saveCertification(cert("tmp"), now: stamp(1))
      return s.deleteCertification(id: "tmp", now: stamp(2))
    }
    await rig.engine.sync()
    let sent = await rig.remote.log
    #expect(!sent.contains { $0.hasPrefix("upsert") } && !sent.contains { $0.hasPrefix("delete") })
  }

  @Test func deletesReachTheServer() async {
    let rig = await Rig()
    defer { rig.cleanup() }
    await rig.remote.put(cert("a", pdf: "u1/a.pdf"))
    await rig.remote.put(file: "u1/a.pdf", Data("pdf".utf8))
    await rig.engine.sync()
    await rig.store.update { $0.deleteCertification(id: "a", now: stamp(5)) }
    await rig.engine.sync()
    let serverCerts = await rig.remote.certs
    let serverFiles = await rig.remote.files
    #expect(serverCerts["a"] == nil && serverFiles["u1/a.pdf"] == nil)
    let end = await rig.state()
    #expect(end.outbox.isEmpty && end.certifications.isEmpty)
  }

  @Test func recordsDeletedOnAnotherDeviceDisappearHere() async throws {
    let rig = await Rig()
    defer { rig.cleanup() }
    await rig.remote.put(cert("a"))
    await rig.remote.put(cert("b"))
    await rig.engine.sync()
    try await rig.remote.softDelete(kind: .certification, id: "b")
    await rig.engine.sync()
    #expect(await rig.state().certifications.map(\.id) == ["a"])
  }
}

@Suite struct SyncProblemTests {
  @Test func aChangeTheServerRefusesIsMarkedFailedAndTheRestStillGoThrough() async {
    let rig = await Rig()
    defer { rig.cleanup() }
    await rig.remote.reject("bad", .rejected("new row violates a check"))
    await rig.store.update { s in
      s.saveCertification(cert("bad", ""), now: stamp(1))
      s.saveCertification(cert("good"), now: stamp(2))
      return StateEffects()
    }
    await rig.engine.sync()
    let s = await rig.state()
    #expect(s.failedCount == 1 && s.outbox.count == 1)
    #expect(s.outbox[0].entityId == "bad" && s.outbox[0].lastError == "new row violates a check")
    #expect(await rig.remote.certs["good"] != nil)
  }

  @Test func retryingAfterTheProblemIsFixedGetsItThrough() async {
    let rig = await Rig()
    defer { rig.cleanup() }
    await rig.remote.reject("a", .rejected("not allowed"))
    await rig.store.update { s in s.saveCertification(cert("a"), now: stamp(1)); return StateEffects() }
    await rig.engine.sync()
    var s = await rig.state()
    #expect(s.failedCount == 1)

    await rig.remote.reject("a", nil)
    await rig.engine.sync()  // a failed change is not retried on its own
    #expect(await rig.state().failedCount == 1)
    await rig.engine.retry(s.outbox[0].id)
    s = await rig.state()
    #expect(s.outbox.isEmpty && s.failedCount == 0)
    #expect(await rig.remote.certs["a"] != nil)
  }

  @Test func temporaryServerTroubleIsRetriedAutomaticallyThenGivenUp() async {
    let rig = await Rig()
    defer { rig.cleanup() }
    await rig.remote.reject("a", .transient("server busy"))
    await rig.store.update { s in s.saveCertification(cert("a"), now: stamp(1)); return StateEffects() }
    for attempt in 1...4 {
      await rig.engine.sync()
      let s = await rig.state()
      #expect(s.outbox[0].status == .pending && s.outbox[0].attempts == attempt)
    }
    await rig.engine.sync()
    #expect(await rig.state().outbox[0].status == .failed)
  }

  @Test func discardingAFailedChangePutsTheRecordBack() async {
    let rig = await Rig()
    defer { rig.cleanup() }
    await rig.remote.put(cert("a", "Original"))
    await rig.engine.sync()
    await rig.remote.reject("a", .rejected("nope"))
    await rig.store.update { s in s.saveCertification(cert("a", "Broken edit"), now: stamp(9)); return StateEffects() }
    await rig.engine.sync()
    let id = await rig.state().outbox[0].id
    await rig.engine.discard(id)
    let s = await rig.state()
    #expect(s.outbox.isEmpty && s.certifications[0].name == "Original")
  }

  @Test func aRecordChangedOnTheServerMeanwhileIsAConflictAndNothingIsOverwritten() async {
    let rig = await Rig()
    defer { rig.cleanup() }
    await rig.remote.put(cert("a", "Base", updated: 1))
    await rig.engine.sync()
    await rig.remote.setDown(.offline)
    await rig.store.update { s in s.saveCertification(cert("a", "My edit"), now: stamp(10)); return StateEffects() }
    // Meanwhile another device changes the same record
    await rig.remote.setDown(nil)
    await rig.remote.put(cert("a", "Their edit", updated: 5))
    await rig.engine.sync()
    let s = await rig.state()
    #expect(s.conflictCount == 1 && s.certifications[0].name == "My edit")
    #expect(await rig.remote.certs["a"]?.name == "Their edit")  // not overwritten
    #expect(await rig.remote.calls("upsert").isEmpty)
  }

  @Test func keepingMineSendsItAndUsingTheirsAdoptsTheirs() async {
    let rig = await Rig()
    defer { rig.cleanup() }
    await rig.remote.put(cert("a", "Base", updated: 1))
    await rig.remote.put(cert("b", "Base b", updated: 1))
    await rig.engine.sync()
    await rig.store.update { s in
      s.saveCertification(cert("a", "Mine a"), now: stamp(10))
      s.saveCertification(cert("b", "Mine b"), now: stamp(11))
      return StateEffects()
    }
    await rig.remote.put(cert("a", "Theirs a", updated: 5))
    await rig.remote.put(cert("b", "Theirs b", updated: 6))
    await rig.engine.sync()
    var s = await rig.state()
    #expect(s.conflictCount == 2)
    let opA = s.outbox.first { $0.entityId == "a" }!.id
    let opB = s.outbox.first { $0.entityId == "b" }!.id
    await rig.engine.keepMine(opA)
    await rig.engine.useServer(opB)
    s = await rig.state()
    #expect(s.outbox.isEmpty)
    #expect(await rig.remote.certs["a"]?.name == "Mine a")
    #expect(s.certifications.first { $0.id == "b" }?.name == "Theirs b")
    #expect(await rig.remote.certs["b"]?.name == "Theirs b")
  }

  @Test func editingARecordTheServerDeletedLetsYouRecreateIt() async throws {
    let rig = await Rig()
    defer { rig.cleanup() }
    await rig.remote.put(cert("a", updated: 1))
    await rig.engine.sync()
    await rig.store.update { s in s.saveCertification(cert("a", "Still wanted"), now: stamp(9)); return StateEffects() }
    try await rig.remote.softDelete(kind: .certification, id: "a")
    await rig.engine.sync()
    let id = await rig.state().outbox[0].id
    #expect(await rig.state().outbox[0].conflict?.serverDeleted == true)
    await rig.engine.keepMine(id)
    #expect(await rig.remote.certs["a"]?.name == "Still wanted")
  }

  @Test func anEditMadeWhileTheRequestIsInFlightIsNotLost() async {
    let rig = await Rig()
    defer { rig.cleanup() }
    await rig.store.update { s in s.saveCertification(cert("a", "v1"), now: stamp(1)); return StateEffects() }
    let store = rig.store
    await rig.remote.hook { _ in
      // The user edits again while the first version is on its way
      await store.update { s in s.saveCertification(cert("a", "v2"), now: stamp(2)); return StateEffects() }
    }
    await rig.engine.sync()
    #expect(await rig.remote.certs["a"]?.name == "v1")
    let mid = await rig.state()
    #expect(mid.outbox.count == 1 && mid.certifications[0].name == "v2")
    await rig.remote.hook(nil)
    await rig.engine.sync()
    #expect(await rig.remote.certs["a"]?.name == "v2")
    #expect(await rig.state().outbox.isEmpty)
  }
}

@Suite struct SyncFileTests {
  @Test func anAttachedFileIsUploadedBeforeTheRecordThatPointsAtIt() async throws {
    let rig = await Rig()
    defer { rig.cleanup() }
    let name = try await rig.store.savePending(Data("%PDF-1.4 hello".utf8), fileExtension: "pdf")
    await rig.store.update { s in s.saveCertification(cert("a"), file: .replace(localName: name, fileExtension: "pdf"), now: stamp(1)) }
    await rig.engine.sync()
    let log = await rig.remote.log
    let up = log.firstIndex(of: "upload:u1/a.pdf")!
    let row = log.firstIndex(of: "upsert:cert:a")!
    #expect(up < row)
    #expect(await rig.remote.files["u1/a.pdf"] == Data("%PDF-1.4 hello".utf8))
    // Uploaded files become the local copy: nothing needs downloading
    #expect(await rig.remote.downloadCount == 0)
    #expect(await rig.store.pendingURL(name) == nil)
    let url = try await rig.engine.fileURL(kind: .certification, id: "a")
    #expect(try Data(contentsOf: url) == Data("%PDF-1.4 hello".utf8))
  }

  @Test func theFileIsOpenableOfflineBeforeItIsUploaded() async throws {
    let rig = await Rig()
    defer { rig.cleanup() }
    await rig.remote.setDown(.offline)
    await rig.engine.setNetwork(online: false, expensive: false)
    let name = try await rig.store.savePending(Data("draft".utf8), fileExtension: "pdf")
    await rig.store.update { s in s.saveCertification(cert("a"), file: .replace(localName: name, fileExtension: "pdf"), now: stamp(1)) }
    let url = try await rig.engine.fileURL(kind: .certification, id: "a")
    #expect(try Data(contentsOf: url) == Data("draft".utf8))
  }

  @Test func removingAFileDeletesItFromTheServer() async throws {
    let rig = await Rig()
    defer { rig.cleanup() }
    await rig.remote.put(cert("a", pdf: "u1/a.pdf"))
    await rig.remote.put(file: "u1/a.pdf", Data("x".utf8))
    await rig.engine.sync()
    await rig.store.update { s in s.saveCertification(cert("a"), file: .remove, now: stamp(9)) }
    await rig.engine.sync()
    let files = await rig.remote.files
    let certs = await rig.remote.certs
    #expect(files["u1/a.pdf"] == nil && certs["a"]?.pdfPath == nil)
  }

  @Test func filesAreDownloadedInTheBackgroundForOfflineReading() async throws {
    let rig = await Rig()
    defer { rig.cleanup() }
    await rig.remote.put(cert("a", pdf: "u1/a.pdf"))
    await rig.remote.put(course("c", file: "u1/courses/c.png"))
    await rig.remote.put(file: "u1/a.pdf", Data("pdf-bytes".utf8))
    await rig.remote.put(file: "u1/courses/c.png", Data("png-bytes".utf8))
    await rig.engine.sync()
    #expect(await rig.remote.downloadCount == 2)
    // Now the network is gone, and both open anyway
    await rig.remote.setDown(.offline)
    await rig.engine.setNetwork(online: false, expensive: false)
    let pdf = try await rig.engine.fileURL(kind: .certification, id: "a")
    let png = try await rig.engine.fileURL(kind: .course, id: "c")
    #expect(try Data(contentsOf: pdf) == Data("pdf-bytes".utf8))
    #expect(png.pathExtension == "png")
    // …and a second sync doesn't download again
    await rig.remote.setDown(nil)
    await rig.engine.setNetwork(online: true, expensive: false)
    await rig.engine.sync()
    #expect(await rig.remote.downloadCount == 2)
  }

  @Test func bigDownloadsWaitForWiFiUnlessTheUserAllowsMobileData() async {
    let rig = await Rig()
    defer { rig.cleanup() }
    await rig.remote.put(cert("a", pdf: "u1/a.pdf"))
    await rig.remote.put(file: "u1/a.pdf", Data("x".utf8))
    await rig.engine.setNetwork(online: true, expensive: true)
    await rig.engine.sync()
    #expect(await rig.remote.downloadCount == 0)  // records came, the file waits
    #expect(await rig.state().certifications.count == 1)
    await rig.engine.setDownloadOnCellular(true)
    await rig.engine.sync()
    #expect(await rig.remote.downloadCount == 1)
  }

  @Test func aFileNotDownloadedYetCannotBeOpenedOffline() async {
    let rig = await Rig()
    defer { rig.cleanup() }
    await rig.remote.put(cert("a", pdf: "u1/a.pdf"))
    await rig.engine.setNetwork(online: true, expensive: true)
    await rig.engine.sync()
    await rig.engine.setNetwork(online: false, expensive: false)
    await #expect(throws: FileAccessError.notAvailableOffline) {
      _ = try await rig.engine.fileURL(kind: .certification, id: "a")
    }
  }

  @Test func filesThatNoLongerBelongAreCleanedUp() async throws {
    let rig = await Rig()
    defer { rig.cleanup() }
    await rig.remote.put(cert("a", pdf: "u1/a.pdf"))
    await rig.remote.put(file: "u1/a.pdf", Data("x".utf8))
    await rig.engine.sync()
    #expect(await rig.store.cachedByteCount() == 1)
    try await rig.remote.softDelete(kind: .certification, id: "a")
    await rig.engine.sync()
    #expect(await rig.store.cachedByteCount() == 0)
  }
}

@Suite struct LocalStoreTests {
  @Test func theStateSurvivesRestartingTheApp() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("certs-store-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let first = LocalStore(root: root)
    await first.open(user: user)
    await first.update { s in
      s.saveCertification(cert("a", "Saved offline"), now: stamp(3))
      s.saveCourse(course("c"), now: stamp(4))
      s.finishSync(at: stamp(5))
      return StateEffects()
    }
    let second = LocalStore(root: root)  // a fresh launch
    let s = await second.open(user: user)
    #expect(s.certifications.map(\.name) == ["Saved offline"] && s.courses.count == 1)
    #expect(s.outbox.count == 2 && s.lastSyncAt == stamp(5))
  }

  @Test func eachUserHasTheirOwnData() async {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("certs-store-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = LocalStore(root: root)
    await store.open(user: "one")
    await store.update { s in s.saveCertification(cert("a"), now: stamp(1)); return StateEffects() }
    let other = await store.open(user: "two")
    #expect(other.certifications.isEmpty && other.userId == "two")
  }

  @Test func anUnreadableStateFileIsKeptAndTheAppStartsFresh() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("certs-store-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let dir = root.appendingPathComponent("users/\(user)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try Data("{ not json".utf8).write(to: dir.appendingPathComponent("state.json"))
    let s = await LocalStore(root: root).open(user: user)
    #expect(s.certifications.isEmpty)
    let kept = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix("state.unreadable") }
    #expect(kept.count == 1)
  }

  @Test func eraseRemovesEverythingForSignOut() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("certs-store-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = LocalStore(root: root)
    await store.open(user: user)
    _ = try await store.savePending(Data("x".utf8), fileExtension: "pdf")
    await store.update { s in s.saveCertification(cert("a"), now: stamp(1)); return StateEffects() }
    await store.erase()
    #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("users/\(user)").path))
  }

  @Test func renamingARecordKeepsItsDownloadedFile() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("certs-store-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = LocalStore(root: root)
    await store.open(user: user)
    let ref = EntityRef(kind: .certification, id: "a")
    await store.update { s in s.certifications = [cert("a", pdf: "u1/a.pdf")]; return StateEffects() }
    try await store.storeCached(Data("pdf".utf8), ref, updatedAt: stamp(0), fileExtension: "pdf")
    await store.update { s in s.saveCertification(cert("a", "Renamed", pdf: "u1/a.pdf"), file: .keep, now: stamp(30)) }
    #expect(await store.cachedURL(ref, updatedAt: stamp(30), fileExtension: "pdf") != nil)
    #expect(await store.cachedURL(ref, updatedAt: stamp(0), fileExtension: "pdf") == nil)
  }
}
