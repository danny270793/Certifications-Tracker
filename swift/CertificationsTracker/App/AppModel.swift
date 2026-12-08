import CertsCore
import CertsData
import Foundation
import SwiftUI

/// What a record's little sync marker shows in lists.
enum SyncBadge {
  case none, waiting, failed, conflict
}

/// Signed-in data for every tab.
///
/// Everything on screen comes from the copy on the device (`LocalStore`), so the app works
/// the same with or without a connection. Edits are written there first and the
/// `SyncEngine` sends them to Supabase whenever it can.
@MainActor @Observable
final class AppModel {
  private(set) var repo: CertsRepository?
  private(set) var isSignedIn = false
  /// The latest picture of the device's data and of the sync. `nil` until the store is open.
  private(set) var snapshot: SyncSnapshot?
  var actionError: String?
  /// Shared by the list and search tabs. Newest earn date first by default.
  var sort = CertificationSort()
  var courseSort = CourseSort()

  /// Big file downloads wait for Wi-Fi unless the user allows mobile data.
  var downloadOnCellular: Bool = UserDefaults.standard.bool(forKey: "app_download_on_cellular") {
    didSet {
      UserDefaults.standard.set(downloadOnCellular, forKey: "app_download_on_cellular")
      let allowed = downloadOnCellular
      let engine = engine
      Task { await engine?.setDownloadOnCellular(allowed) }
    }
  }

  private var store: LocalStore { LocalStore.shared }
  private var engine: SyncEngine?
  private var startedFor: String?
  private var tasks: [Task<Void, Never>] = []

  init() {
    repo = CertsConfig.fromBundle().map { CertsRepository(config: $0) }
    isSignedIn = repo?.hasSession ?? false
    // Show the saved data in the very first frame: no loader while the device has data.
    if isSignedIn, let user = repo?.userId, let saved = LocalStore.shared.savedState(user: user) {
      snapshot = SyncSnapshot(state: saved)
    }
    if let repo {
      Task { await observeAuth(repo) }
      if isSignedIn { Task { await start() } }
    }
  }

  private func observeAuth(_ repo: CertsRepository) async {
    for await (_, session) in repo.client.auth.authStateChanges {
      let signedIn = session != nil
      if signedIn != isSignedIn {
        isSignedIn = signedIn
        if signedIn { await start() } else { await stop(erase: true) }
      }
    }
  }

  // MARK: Starting and stopping

  /// Opens the data on the device, shows it right away, then starts keeping it in step with
  /// the server in the background.
  private func start() async {
    guard let repo, let user = repo.userId, startedFor != user else { return }
    startedFor = user
    let opened = await store.open(user: user)
    let engine = SyncEngine(remote: repo, store: store)
    self.engine = engine
    if snapshot == nil { snapshot = SyncSnapshot(state: opened) }
    await engine.setDownloadOnCellular(downloadOnCellular)

    tasks.append(
      Task { [weak self] in
        for await next in engine.snapshots { self?.snapshot = next }
      })
    tasks.append(
      Task {
        let monitor = NetworkMonitor()
        for await status in monitor.updates {
          await engine.setNetwork(online: status.isOnline, expensive: status.isExpensive)
        }
      })
    tasks.append(
      Task {
        await engine.publish()
        await engine.sync()
        // Safety net: even if nothing else triggers a sync, try now and then.
        while !Task.isCancelled {
          try? await Task.sleep(for: .seconds(300))
          await engine.sync()
        }
      })
  }

  private func stop(erase: Bool) async {
    tasks.forEach { $0.cancel() }
    tasks = []
    engine = nil
    startedFor = nil
    snapshot = nil
    if erase { await store.erase() }
  }

  /// Called when the app comes back to the foreground.
  func syncSoon() {
    let engine = engine
    Task { await engine?.syncSoon(after: .milliseconds(200)) }
  }

  /// Pull to refresh, the retry buttons and "Sync now".
  func reload() async { await engine?.sync() }

  func signIn(email: String, password: String) async throws {
    guard let repo else { throw CertsError.notConfigured }
    try await repo.signIn(email: email, password: password)
    isSignedIn = true
    await start()
  }

  /// The user has already been warned about unsent changes (see `unsentCount`).
  func signOut() async {
    await stop(erase: true)
    try? await repo?.signOut()
    isSignedIn = false
  }

  // MARK: What the screens show

  private var state: LocalState { snapshot?.state ?? LocalState() }

  var certifications: [Certification] { state.certifications }
  var courses: [Course] { state.courses }

  /// Tags already in use, most used first. Feeds the suggestions while typing.
  var knownTags: [String] { TagTools.allTags(in: certifications) }

  var stats: CertificationStats { CertificationStats(certifications) }

  /// Tags already used by courses, most used first.
  var knownCourseTags: [String] { TagTools.allTags(of: courses.map(\.tags)) }

  /// Providers already used by courses, most used first.
  var knownProviders: [String] {
    var counts: [String: (shown: String, count: Int)] = [:]
    for course in courses {
      let name = course.provider.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !name.isEmpty else { continue }
      let key = name.lowercased()
      counts[key] = (counts[key]?.shown ?? name, (counts[key]?.count ?? 0) + 1)
    }
    return counts.values.sorted { $0.count != $1.count ? $0.count > $1.count : $0.shown < $1.shown }.map(\.shown)
  }

  var courseStats: CourseStats { CourseStats(courses) }

  func course(_ id: String) -> Course? { courses.first { $0.id == id } }

  func certification(_ id: String) -> Certification? { certifications.first { $0.id == id } }

  // MARK: Sync status

  var phase: SyncSnapshot.Phase { snapshot?.phase ?? .idle }
  var isOnline: Bool { snapshot?.isOnline ?? true }
  var isSyncing: Bool { phase == .syncing }
  var lastSyncAt: Date? { state.lastSyncAt }
  var outbox: [PendingOp] { state.outbox.sorted { $0.createdAt < $1.createdAt } }
  /// Changes made on this device that the server doesn't have yet.
  var unsentCount: Int { state.outbox.count }
  var waitingCount: Int { state.pendingCount }
  var attentionCount: Int { state.needsAttentionCount }
  var filesMissing: Int { snapshot?.filesMissing ?? 0 }
  var filesDone: Int { snapshot?.filesDone ?? 0 }
  var filesTotal: Int { snapshot?.filesTotal ?? 0 }

  /// A new device has nothing to show until the first download is done.
  private var hasNothingYet: Bool {
    state.lastSyncAt == nil && state.certifications.isEmpty && state.courses.isEmpty && state.outbox.isEmpty
  }

  /// False only on a brand-new install, until the first download has finished.
  var loaded: Bool { snapshot != nil && !hasNothingYet }

  /// Why a brand-new install has no data, when it isn't just "still downloading".
  var loadError: String? {
    guard hasNothingYet, snapshot != nil else { return nil }
    switch phase {
    case .offline: return L("firstSyncOffline")
    case .failed: return L("loadError")
    case .idle, .syncing: return nil
    }
  }

  func badge(_ kind: EntityKind, _ id: String) -> SyncBadge {
    guard let op = state.op(for: EntityRef(kind: kind, id: id)) else { return .none }
    switch op.status {
    case .pending: return .waiting
    case .failed: return .failed
    case .conflict: return .conflict
    }
  }

  // MARK: Editing. Always works: it only touches the device, then syncs in the background.

  /// Saves the certification and its PDF change. Returns the saved record, or nil if it failed.
  func save(_ certification: Certification, pdf: PDFChange) async -> Certification? {
    do {
      let file: FileEdit =
        switch pdf {
        case .keep: .keep
        case .remove: .remove
        case .replace(let data):
          .replace(localName: try await store.savePending(data, fileExtension: "pdf"), fileExtension: "pdf")
        }
      let next = await store.update { $0.saveCertification(certification, file: file) }
      await changed(next)
      return next.certifications.first { $0.id == certification.id }
    } catch {
      CertsLog.error("save certification", error)
      actionError = L("saveFailed")
      return nil
    }
  }

  @discardableResult
  func delete(_ certification: Certification) async -> Bool {
    let id = certification.id
    let next = await store.update { $0.deleteCertification(id: id) }
    await changed(next)
    return true
  }

  /// Saves the course and its file change. Returns the saved record, or nil if it failed.
  func saveCourse(_ course: Course, file change: CourseFileChange) async -> Course? {
    do {
      let file: FileEdit =
        switch change {
        case .keep: .keep
        case .remove: .remove
        case .replace(let data, let ext):
          .replace(localName: try await store.savePending(data, fileExtension: ext), fileExtension: ext)
        }
      let next = await store.update { $0.saveCourse(course, file: file) }
      await changed(next)
      return next.courses.first { $0.id == course.id }
    } catch {
      CertsLog.error("save course", error)
      actionError = L("saveFailed")
      return nil
    }
  }

  @discardableResult
  func deleteCourse(_ course: Course) async -> Bool {
    let id = course.id
    let next = await store.update { $0.deleteCourse(id: id) }
    await changed(next)
    return true
  }

  /// Shows an edit at once and asks the engine to send it soon.
  private func changed(_ next: LocalState) async {
    var current = snapshot ?? SyncSnapshot(state: next)
    current.state = next
    snapshot = current
    await engine?.publish()
    await engine?.syncSoon()
  }

  // MARK: Files

  /// The local copy of a record's attached file. Downloads it if needed and possible.
  /// With [refresh] the saved copy is skipped and the file is downloaded again.
  func fileURL(_ kind: EntityKind, id: String, refresh: Bool = false) async throws -> URL {
    guard let engine else { throw FileAccessError.noFile }
    return try await engine.fileURL(kind: kind, id: id, forceDownload: refresh)
  }

  // MARK: Fixing sync problems

  func retry(_ op: PendingOp) async { await engine?.retry(op.id) }
  func retryAllFailed() async { await engine?.retryAllFailed() }
  func keepMine(_ op: PendingOp) async { await engine?.keepMine(op.id) }
  func useServer(_ op: PendingOp) async { await engine?.useServer(op.id) }
  func discard(_ op: PendingOp) async { await engine?.discard(op.id) }
}
