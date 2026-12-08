import CertsCore
import Foundation

/// What the UI needs to show about syncing, in one value.
public struct SyncSnapshot: Sendable, Equatable {
  public enum Phase: Sendable, Equatable {
    case idle
    case syncing
    /// The server can't be reached. The app keeps working from the device.
    case offline
    /// Refreshing from the server failed for a reason other than the network.
    case failed(String)
  }

  public var phase: Phase = .idle
  /// Everything on the device: records and the queue of changes.
  public var state: LocalState
  public var isOnline = true
  /// Files downloaded so far in this run, and how many this run has to download.
  public var filesDone = 0
  public var filesTotal = 0
  /// Files that aren't on the device yet (for example waiting for Wi-Fi).
  public var filesMissing = 0

  public init(state: LocalState) {
    self.state = state
  }

  public var isSyncing: Bool { phase == .syncing }
}

public enum FileAccessError: Error, Equatable {
  /// The record has no attached file.
  case noFile
  /// The file isn't on the device and there is no connection to get it.
  case notAvailableOffline
}

/// Keeps the device and the server in step. It never blocks the UI: edits are applied to the
/// `LocalStore` first, and this engine sends them whenever it can.
///
/// One run does three things, in order:
/// 1. **Pull**: fetch the server's data and merge it in, flagging records that were changed
///    in two places (see `LocalState.reconcile`).
/// 2. **Push**: send the queued changes, oldest first. A network failure stops the run and
///    leaves everything queued; a refusal marks that one change as failed and carries on.
/// 3. **Files**: download the attached files that aren't on the device yet.
public actor SyncEngine {
  public nonisolated let snapshots: AsyncStream<SyncSnapshot>
  private let continuation: AsyncStream<SyncSnapshot>.Continuation

  private let remote: CertsRemote
  private let store: LocalStore
  private let timeouts: SyncTimeouts

  private var phase: SyncSnapshot.Phase = .idle
  private var online = true
  private var expensive = false
  private var downloadOnCellular = false
  private var filesDone = 0
  private var filesTotal = 0
  private var filesMissing = 0

  private var running = false
  private var rerun = false
  private var waiters: [CheckedContinuation<Void, Never>] = []
  private var debounce: Task<Void, Never>?

  private static let parallelDownloads = 3

  public init(remote: CertsRemote, store: LocalStore, timeouts: SyncTimeouts = SyncTimeouts()) {
    self.remote = remote
    self.store = store
    self.timeouts = timeouts
    (snapshots, continuation) = AsyncStream.makeStream(of: SyncSnapshot.self, bufferingPolicy: .bufferingNewest(1))
  }

  deinit { continuation.finish() }

  // MARK: Inputs

  /// The connection changed. Coming back online starts a sync.
  public func setNetwork(online: Bool, expensive: Bool) async {
    let cameBack = online && !self.online
    self.online = online
    self.expensive = expensive
    if !online, !running { phase = .offline }
    await publish()
    if cameBack { syncSoon(after: .milliseconds(400)) }
  }

  public func setDownloadOnCellular(_ allowed: Bool) {
    downloadOnCellular = allowed
    if allowed, expensive { syncSoon(after: .milliseconds(200)) }
  }

  public func currentPhase() -> SyncSnapshot.Phase { phase }

  /// Pushes the latest state to the UI.
  public func publish() async {
    var snapshot = SyncSnapshot(state: await store.snapshot())
    snapshot.phase = phase
    snapshot.isOnline = online
    snapshot.filesDone = filesDone
    snapshot.filesTotal = filesTotal
    snapshot.filesMissing = filesMissing
    continuation.yield(snapshot)
  }

  // MARK: Running

  /// Syncs now and returns when it is done. If a run is already going, this waits for it
  /// and then makes sure everything queued meanwhile is sent too.
  public func sync() async {
    if running {
      rerun = true
      await withCheckedContinuation { waiters.append($0) }
      return
    }
    running = true
    repeat {
      rerun = false
      await runOnce()
    } while rerun && phase != .offline  // no point in retrying at once when the server can't be reached
    rerun = false
    running = false
    let pending = waiters
    waiters = []
    pending.forEach { $0.resume() }
  }

  /// Syncs shortly, folding several requests into one run. Used after edits.
  public func syncSoon(after delay: Duration = .milliseconds(600)) {
    debounce?.cancel()
    debounce = Task { [weak self] in
      try? await Task.sleep(for: delay)
      guard !Task.isCancelled else { return }
      await self?.sync()
    }
  }

  private func runOnce() async {
    guard online else {
      phase = .offline
      await publish()
      return
    }
    phase = .syncing
    filesDone = 0
    filesTotal = 0
    await publish()

    // 1. Pull
    do {
      let remote = self.remote
      async let certifications = withDeadline(timeouts.pull) { try await remote.fetchCertifications() }
      async let courses = withDeadline(timeouts.pull) { try await remote.fetchCourses() }
      let (c, k) = try await (certifications, courses)
      await store.update { $0.reconcile(certifications: c, courses: k) }
    } catch {
      switch classify(error) {
      case .offline: phase = .offline
      case .transient(let message), .rejected(let message): phase = .failed(message)
      }
      await publish()
      return
    }
    await publish()

    // 2. Push
    for op in await store.snapshot().readyOps {
      switch await push(op.id) {
      case .done, .failed:
        await publish()
      case .offline:
        phase = .offline
        await publish()
        return
      }
    }

    await store.update { $0.finishSync(); return StateEffects() }

    // 3. Files
    let sawOffline = await downloadMissingFiles()
    phase = sawOffline ? .offline : .idle
    await publish()
  }

  // MARK: Pushing one change

  private enum PushResult { case done, failed, offline }

  private func push(_ opID: UUID) async -> PushResult {
    let snap = await store.snapshot()
    guard let op = snap.op(id: opID), op.status == .pending else { return .done }
    do {
      switch op.action {
      case .delete:
        try await limited(timeouts.write) { try await $0.softDelete(kind: op.kind, id: op.entityId) }
        if let path = op.serverFilePath { try? await limited(timeouts.write) { try await $0.removeFile(path: path) } }
        await store.update { s in
          s.finishPush(opID, sentStamp: op.updatedAt, sentUpdatedAt: nil, sentFile: .keep, sentPath: nil)
          return StateEffects()
        }

      case .upsert:
        guard let sent = Self.entity(for: op, in: snap) else {
          // The record is gone from the device: nothing left to send
          await store.update { s in
            s.complete(opID)
            return StateEffects()
          }
          return .done
        }
        var uploaded = op.fileUploaded
        if case .replace(let name, let ext) = op.file, !op.fileUploaded {
          guard let path = sent.path else { throw RemoteError.rejected("The file has no destination.") }
          let data: Data
          do { data = try await store.readPending(name) } catch {
            throw RemoteError.rejected("The file saved on this device could not be found.")
          }
          try await limited(timeouts.file) {
            try await $0.upload(path: path, data: data, contentType: RemotePath.contentType(forExtension: ext))
          }
          await store.update { s in
            s.recordFileUploaded(opID)
            return StateEffects()
          }
          uploaded = true
        }
        switch sent.value {
        case .certification(let c): try await limited(timeouts.write) { try await $0.upsert(c) }
        case .course(let c): try await limited(timeouts.write) { try await $0.upsert(c) }
        }
        if let old = op.serverFilePath, old != sent.path {
          try? await limited(timeouts.write) { try await $0.removeFile(path: old) }
        }

        await store.update { s in
          s.finishPush(
            opID, sentStamp: op.updatedAt, sentUpdatedAt: sent.updatedAt, sentFile: op.file,
            sentPath: sent.path)
          return StateEffects()
        }
        if case .replace(let name, let ext) = op.file, uploaded {
          await store.adoptPending(name, as: op.ref, updatedAt: sent.updatedAt, fileExtension: ext)
        }
      }
      return .done
    } catch {
      switch classify(error) {
      case .offline:
        return .offline
      case .transient(let message):
        await store.update { s in
          s.markFailed(opID, message: message, transient: true)
          return StateEffects()
        }
        return .failed
      case .rejected(let message):
        await store.update { s in
          s.markFailed(opID, message: message, transient: false)
          return StateEffects()
        }
        return .failed
      }
    }
  }

  private enum SentValue {
    case certification(Certification)
    case course(Course)
  }

  private struct Sent {
    var value: SentValue
    var path: String?
    var updatedAt: Date
  }

  private static func entity(for op: PendingOp, in state: LocalState) -> Sent? {
    switch op.kind {
    case .certification:
      guard let c = state.certifications.first(where: { $0.id == op.entityId }) else { return nil }
      return Sent(value: .certification(c), path: c.pdfPath, updatedAt: c.updatedAt)
    case .course:
      guard let c = state.courses.first(where: { $0.id == op.entityId }) else { return nil }
      return Sent(value: .course(c), path: c.filePath, updatedAt: c.updatedAt)
    }
  }

  /// One request to the server, with a time limit (see `SyncTimeouts`).
  private func limited<T: Sendable>(
    _ limit: Duration, _ call: @escaping @Sendable (CertsRemote) async throws -> T
  ) async throws -> T {
    let remote = self.remote
    return try await withDeadline(limit) { try await call(remote) }
  }

  private func classify(_ error: Error) -> RemoteError {
    if let remote = error as? RemoteError { return remote }
    if isOfflineError(error) { return .offline }
    return .rejected(error.localizedDescription)
  }

  // MARK: Your choices on a problem

  public func retry(_ opID: UUID) async {
    await store.update { s in
      s.retry(opID)
      return StateEffects()
    }
    await publish()
    await sync()
  }

  public func retryAllFailed() async {
    await store.update { s in
      s.retryAllFailed()
      return StateEffects()
    }
    await publish()
    await sync()
  }

  public func keepMine(_ opID: UUID) async {
    await store.update { s in
      s.keepMine(opID)
      return StateEffects()
    }
    await publish()
    await sync()
  }

  public func useServer(_ opID: UUID) async {
    await store.update { $0.useServer(opID) }
    await publish()
    await sync()
  }

  public func discard(_ opID: UUID) async {
    await store.update { $0.discard(opID) }
    await publish()
  }

  // MARK: Files

  private struct FileJob: Sendable {
    var ref: EntityRef
    var path: String
    var updatedAt: Date
    var fileExtension: String
  }

  /// Downloads the files that aren't on the device yet. Returns true if the connection dropped.
  private func downloadMissingFiles() async -> Bool {
    let snap = await store.snapshot()
    var jobs: [FileJob] = []
    var keep = Set<String>()
    var files: [(EntityRef, String?, Date)] = []
    files += snap.certifications.map { (EntityRef(kind: .certification, id: $0.id), $0.pdfPath, $0.updatedAt) }
    files += snap.courses.map { (EntityRef(kind: .course, id: $0.id), $0.filePath, $0.updatedAt) }
    for (ref, path, updatedAt) in files {
      guard let path else { continue }
      let ext = (path as NSString).pathExtension
      keep.insert(LocalStore.cachedName(ref, updatedAt: updatedAt, fileExtension: ext))
      if let op = snap.op(for: ref), case .replace = op.file { continue }  // the new file is on the device
      if await store.cachedURL(ref, updatedAt: updatedAt, fileExtension: ext) == nil {
        jobs.append(FileJob(ref: ref, path: path, updatedAt: updatedAt, fileExtension: ext))
      }
    }
    await store.pruneCache(keeping: keep)

    // Big downloads wait for Wi-Fi unless the user allowed mobile data
    guard !jobs.isEmpty, !expensive || downloadOnCellular else {
      filesMissing = jobs.count
      return false
    }
    filesTotal = jobs.count
    filesMissing = jobs.count
    await publish()

    var sawOffline = false
    await withTaskGroup(of: Bool.self) { group in
      var iterator = jobs.makeIterator()
      var active = 0
      while active < Self.parallelDownloads, let job = iterator.next() {
        group.addTask { await self.download(job) }
        active += 1
      }
      for await wentOffline in group {
        active -= 1
        if wentOffline { sawOffline = true }
        if !sawOffline, let job = iterator.next() {
          group.addTask { await self.download(job) }
          active += 1
        }
      }
    }
    return sawOffline
  }

  /// Returns true when the connection dropped.
  private func download(_ job: FileJob) async -> Bool {
    do {
      let data = try await limited(timeouts.file) { try await $0.download(path: job.path) }
      try await store.storeCached(data, job.ref, updatedAt: job.updatedAt, fileExtension: job.fileExtension)
      filesDone += 1
      filesMissing = max(0, filesMissing - 1)
      await publish()
      return false
    } catch {
      if case .offline = classify(error) { return true }
      CertsLog.error("could not download \(job.path)", error)  // one bad file must not stop the rest
      return false
    }
  }

  /// A local copy of the record's attached file. Uses what is on the device, and only goes
  /// to the network for a file that hasn't been downloaded yet.
  /// With [forceDownload] the saved copy is ignored and the file is downloaded again, replacing it.
  /// That is how a copy that went stale is refreshed. A file still waiting to be uploaded always wins:
  /// it is newer than anything on the server.
  public func fileURL(kind: EntityKind, id: String, forceDownload: Bool = false) async throws -> URL {
    let snap = await store.snapshot()
    let ref = EntityRef(kind: kind, id: id)
    let path: String?
    let updatedAt: Date
    switch kind {
    case .certification:
      guard let c = snap.certifications.first(where: { $0.id == id }) else { throw FileAccessError.noFile }
      (path, updatedAt) = (c.pdfPath, c.updatedAt)
    case .course:
      guard let c = snap.courses.first(where: { $0.id == id }) else { throw FileAccessError.noFile }
      (path, updatedAt) = (c.filePath, c.updatedAt)
    }
    guard let path else { throw FileAccessError.noFile }

    if let op = snap.op(for: ref), case .replace(let name, _) = op.file {
      if let url = await store.pendingURL(name) { return url }
    }
    let ext = (path as NSString).pathExtension
    if !forceDownload, let url = await store.cachedURL(ref, updatedAt: updatedAt, fileExtension: ext) { return url }
    guard online else { throw FileAccessError.notAvailableOffline }
    do {
      let data = try await limited(timeouts.file) { try await $0.download(path: path) }
      return try await store.storeCached(data, ref, updatedAt: updatedAt, fileExtension: ext)
    } catch {
      if case .offline = classify(error) { throw FileAccessError.notAvailableOffline }
      throw error
    }
  }
}
