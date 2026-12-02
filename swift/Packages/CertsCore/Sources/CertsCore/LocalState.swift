import Foundation

// The local-first model. Everything the app shows lives in `LocalState`, on the device.
// Edits change it immediately and are recorded as `PendingOp`s (the "outbox"). The sync
// engine later pushes the outbox to the server and refreshes the data from it. This file
// has all the rules and no I/O, so it is easy to test.

public enum OpAction: String, Codable, Sendable {
  case upsert
  case delete
}

public enum OpStatus: String, Codable, Sendable {
  /// Waiting to be sent (or to be retried).
  case pending
  /// The server refused it, or it failed too many times. Needs the user.
  case failed
  /// The record changed on the server since this edit was based on it. Needs the user.
  case conflict
}

/// What an offline edit did to the record's attached file.
public enum FileEdit: Codable, Sendable, Equatable {
  case keep
  /// A new file, saved on the device as `localName` until it is uploaded.
  case replace(localName: String, fileExtension: String)
  case remove
}

public struct EntityRef: Hashable, Codable, Sendable {
  public var kind: EntityKind
  public var id: String

  public init(kind: EntityKind, id: String) {
    self.kind = kind
    self.id = id
  }
}

/// Why an edit can't go through as it is.
public struct ConflictInfo: Codable, Sendable, Equatable {
  /// The record no longer exists on the server.
  public var serverDeleted: Bool
  public var serverUpdatedAt: Date?
  /// The server's current version of the record (JSON), so it can be adopted offline.
  public var serverSnapshot: Data?

  public init(serverDeleted: Bool, serverUpdatedAt: Date?, serverSnapshot: Data?) {
    self.serverDeleted = serverDeleted
    self.serverUpdatedAt = serverUpdatedAt
    self.serverSnapshot = serverSnapshot
  }
}

/// One change waiting to reach the server. There is at most one per record: later edits
/// are folded into it.
public struct PendingOp: Codable, Identifiable, Sendable, Equatable {
  public var id: UUID
  public var kind: EntityKind
  public var entityId: String
  /// The record's name, for the sync screen.
  public var title: String
  public var action: OpAction
  /// The record has never existed on the server.
  public var isCreate: Bool
  /// The server version this edit started from. A different server version means a conflict.
  public var baseUpdatedAt: Date?
  /// The record before the first offline edit (JSON). Lets "discard" put it back.
  public var original: Data?
  /// The attached file's path on the server before this edit, to clean up afterwards.
  public var serverFilePath: String?
  public var file: FileEdit
  /// The new file already reached the server (so a retry skips the upload).
  public var fileUploaded: Bool
  public var status: OpStatus
  public var attempts: Int
  public var lastError: String?
  public var conflict: ConflictInfo?
  public var createdAt: Date
  public var updatedAt: Date

  public init(
    id: UUID = UUID(), kind: EntityKind, entityId: String, title: String, action: OpAction,
    isCreate: Bool, baseUpdatedAt: Date?, original: Data?, serverFilePath: String?,
    file: FileEdit, now: Date
  ) {
    self.id = id
    self.kind = kind
    self.entityId = entityId
    self.title = title
    self.action = action
    self.isCreate = isCreate
    self.baseUpdatedAt = baseUpdatedAt
    self.original = original
    self.serverFilePath = serverFilePath
    self.file = file
    fileUploaded = false
    status = .pending
    attempts = 0
    lastError = nil
    conflict = nil
    createdAt = now
    updatedAt = now
  }

  public var ref: EntityRef { EntityRef(kind: kind, id: entityId) }
}

/// What a change to the state asks the storage layer to clean up.
public struct StateEffects: Sendable, Equatable {
  /// Files saved on the device for uploads that will never happen.
  public var droppedPendingFiles: [String] = []
  /// Records that left the device (so their downloaded files can go too).
  public var removedEntities: [EntityRef] = []
  /// Records whose attached file was replaced or removed: the old downloaded copy is stale.
  public var staleFiles: [EntityRef] = []
  /// Downloaded files are named after the record's version. Editing something else keeps
  /// the same file, so its name has to follow the record's new version.
  public var renamedFiles: [FileRename] = []

  public init() {}

  mutating func merge(_ other: StateEffects) {
    droppedPendingFiles += other.droppedPendingFiles
    removedEntities += other.removedEntities
    staleFiles += other.staleFiles
    renamedFiles += other.renamedFiles
  }
}

public struct FileRename: Sendable, Equatable {
  public var ref: EntityRef
  public var from: Date
  public var to: Date
}

public struct LocalState: Codable, Sendable, Equatable {
  public var version = 1
  public var userId: String?
  public var certifications: [Certification] = []
  public var courses: [Course] = []
  public var outbox: [PendingOp] = []
  /// When the data was last refreshed from the server.
  public var lastSyncAt: Date?

  public init(userId: String? = nil) {
    self.userId = userId
  }

  // MARK: Queries

  public func op(for ref: EntityRef) -> PendingOp? {
    outbox.first { $0.kind == ref.kind && $0.entityId == ref.id }
  }

  public func op(id: UUID) -> PendingOp? { outbox.first { $0.id == id } }

  public func hasPendingChange(_ kind: EntityKind, _ id: String) -> Bool {
    op(for: EntityRef(kind: kind, id: id)) != nil
  }

  public var pendingCount: Int { outbox.filter { $0.status == .pending }.count }
  public var failedCount: Int { outbox.filter { $0.status == .failed }.count }
  public var conflictCount: Int { outbox.filter { $0.status == .conflict }.count }
  /// Changes that need the user to do something.
  public var needsAttentionCount: Int { failedCount + conflictCount }

  /// The ops that are ready to be sent, oldest first.
  public var readyOps: [PendingOp] {
    outbox.filter { $0.status == .pending }.sorted { $0.createdAt < $1.createdAt }
  }

  // MARK: Editing (always works, online or not)

  @discardableResult
  public mutating func saveCertification(
    _ certification: Certification, file: FileEdit = .keep, now: Date = .now
  ) -> StateEffects {
    save(certification, file: file, now: now, array: \.certifications)
  }

  @discardableResult
  public mutating func saveCourse(
    _ course: Course, file: FileEdit = .keep, now: Date = .now
  ) -> StateEffects {
    save(course, file: file, now: now, array: \.courses)
  }

  @discardableResult
  public mutating func deleteCertification(id: String, now: Date = .now) -> StateEffects {
    delete(id: id, now: now, array: \.certifications)
  }

  @discardableResult
  public mutating func deleteCourse(id: String, now: Date = .now) -> StateEffects {
    delete(id: id, now: now, array: \.courses)
  }

  private mutating func save<T: SyncEntity>(
    _ input: T, file: FileEdit, now: Date, array: WritableKeyPath<LocalState, [T]>
  ) -> StateEffects {
    var effects = StateEffects()
    var entity = input
    let stamp = now.roundedToMillis
    entity.updatedAt = stamp
    let existing = self[keyPath: array].first { $0.id == entity.id }
    let user = userId ?? "unknown"

    var op: PendingOp
    let existingIndex = outbox.firstIndex { $0.kind == T.kind && $0.entityId == entity.id }
    if let i = existingIndex {
      op = outbox[i]
      op.action = .upsert
      let (merged, dropped) = Self.merge(old: op.file, new: file)
      op.file = merged
      effects.droppedPendingFiles += dropped
      if case .replace = file { op.fileUploaded = false }
      op.title = entity.syncTitle
      if op.status != .conflict { op.status = .pending }
      op.attempts = 0
      op.lastError = nil
      op.updatedAt = stamp
      outbox[i] = op
    } else {
      op = PendingOp(
        kind: T.kind, entityId: entity.id, title: entity.syncTitle, action: .upsert,
        isCreate: existing == nil, baseUpdatedAt: existing?.updatedAt,
        original: existing.flatMap { try? JSONEncoder().encode($0) },
        serverFilePath: existing?.remoteFilePath, file: file, now: stamp)
      outbox.append(op)
    }

    // The record already points where the file will be, even before it is uploaded
    let ref = EntityRef(kind: T.kind, id: entity.id)
    switch op.file {
    case .keep:
      entity.remoteFilePath = existing?.remoteFilePath ?? input.remoteFilePath
    case .replace(_, let ext):
      entity.remoteFilePath = T.remotePath(user: user, id: entity.id, fileExtension: ext)
    case .remove:
      entity.remoteFilePath = nil
    }
    switch file {
    case .keep:
      if let existing, existing.remoteFilePath != nil, !existing.updatedAt.isSame(as: stamp) {
        effects.renamedFiles.append(FileRename(ref: ref, from: existing.updatedAt, to: stamp))
      }
    case .replace, .remove:
      effects.staleFiles.append(ref)
    }

    if let at = self[keyPath: array].firstIndex(where: { $0.id == entity.id }) {
      self[keyPath: array][at] = entity
    } else {
      self[keyPath: array].append(entity)
    }
    return effects
  }

  private mutating func delete<T: SyncEntity>(
    id: String, now: Date, array: WritableKeyPath<LocalState, [T]>
  ) -> StateEffects {
    var effects = StateEffects()
    guard let at = self[keyPath: array].firstIndex(where: { $0.id == id }) else { return effects }
    let existing = self[keyPath: array].remove(at: at)
    effects.removedEntities.append(EntityRef(kind: T.kind, id: id))

    if let i = outbox.firstIndex(where: { $0.kind == T.kind && $0.entityId == id }) {
      var op = outbox[i]
      if case .replace(let name, _) = op.file { effects.droppedPendingFiles.append(name) }
      if op.isCreate {
        // It never reached the server: nothing to tell it
        outbox.remove(at: i)
      } else {
        op.action = .delete
        op.file = .keep
        op.fileUploaded = false
        op.status = .pending
        op.attempts = 0
        op.lastError = nil
        op.conflict = nil
        op.updatedAt = now
        outbox[i] = op
      }
    } else {
      outbox.append(
        PendingOp(
          kind: T.kind, entityId: id, title: existing.syncTitle, action: .delete,
          isCreate: false, baseUpdatedAt: existing.updatedAt,
          original: try? JSONEncoder().encode(existing),
          serverFilePath: existing.remoteFilePath, file: .keep, now: now))
    }
    return effects
  }

  /// Folds a new file edit into the one already waiting.
  static func merge(old: FileEdit, new: FileEdit) -> (FileEdit, [String]) {
    func localName(_ edit: FileEdit) -> String? {
      if case .replace(let name, _) = edit { name } else { nil }
    }
    switch new {
    case .keep:
      return (old, [])
    case .replace(let name, _):
      let dropped = localName(old).flatMap { $0 == name ? nil : $0 }
      return (new, dropped.map { [$0] } ?? [])
    case .remove:
      return (.remove, localName(old).map { [$0] } ?? [])
    }
  }

  // MARK: Refresh from the server

  /// Merges a fresh copy of the server's data. Records with a pending change are left
  /// alone, except that a server change they weren't based on turns into a conflict.
  @discardableResult
  public mutating func reconcile(
    certifications server: [Certification], courses serverCourses: [Course]
  ) -> StateEffects {
    var effects = StateEffects()
    effects.merge(reconcile(server: server, array: \.certifications))
    effects.merge(reconcile(server: serverCourses, array: \.courses))
    return effects
  }

  private mutating func reconcile<T: SyncEntity>(
    server: [T], array: WritableKeyPath<LocalState, [T]>
  ) -> StateEffects {
    var effects = StateEffects()
    let serverById = Dictionary(server.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })

    // 1. Pending changes: drop the ones the server already has, flag the ones that clash
    for op in outbox where op.kind == T.kind {
      guard let i = outbox.firstIndex(where: { $0.id == op.id }) else { continue }
      let serverEntity = serverById[op.entityId]
      let mine = self[keyPath: array].first { $0.id == op.entityId }
      switch op.action {
      case .delete:
        if serverEntity == nil { outbox.remove(at: i) }  // already gone
      case .upsert:
        if let s = serverEntity, let mine, s.updatedAt.isSame(as: mine.updatedAt) {
          // A previous attempt got through before the app could note it
          if case .replace(let name, _) = op.file { effects.droppedPendingFiles.append(name) }
          outbox.remove(at: i)
        } else if op.status == .failed {
          continue
        } else if let s = serverEntity {
          if op.isCreate { continue }
          if let base = op.baseUpdatedAt, !s.updatedAt.isSame(as: base) {
            outbox[i].status = .conflict
            outbox[i].conflict = ConflictInfo(
              serverDeleted: false, serverUpdatedAt: s.updatedAt,
              serverSnapshot: try? JSONEncoder().encode(s))
          } else if op.status == .conflict {
            // The server went back to what this edit was based on
            outbox[i].status = .pending
            outbox[i].conflict = nil
          }
        } else if !op.isCreate {
          outbox[i].status = .conflict
          outbox[i].conflict = ConflictInfo(
            serverDeleted: true, serverUpdatedAt: nil, serverSnapshot: nil)
        }
      }
    }

    // 2. Take the server's version of every record without a pending change
    let pendingIds = Set(outbox.filter { $0.kind == T.kind }.map(\.entityId))
    for s in server where !pendingIds.contains(s.id) {
      if let at = self[keyPath: array].firstIndex(where: { $0.id == s.id }) {
        if self[keyPath: array][at] != s { self[keyPath: array][at] = s }
      } else {
        self[keyPath: array].append(s)
      }
    }

    // 3. Records that were deleted elsewhere
    let gone = self[keyPath: array].filter { serverById[$0.id] == nil && !pendingIds.contains($0.id) }
    if !gone.isEmpty {
      self[keyPath: array].removeAll { e in gone.contains { $0.id == e.id } }
      effects.removedEntities += gone.map { EntityRef(kind: T.kind, id: $0.id) }
    }
    return effects
  }

  public mutating func finishSync(at date: Date = .now) {
    lastSyncAt = date
  }

  // MARK: Progress of a push

  /// The change reached the server.
  @discardableResult
  public mutating func complete(_ opID: UUID) -> PendingOp? {
    guard let i = outbox.firstIndex(where: { $0.id == opID }) else { return nil }
    return outbox.remove(at: i)
  }

  /// A change reached the server. If the user edited the same record while it was being
  /// sent, the newer edit stays queued, now based on what was just sent.
  /// Returns true when the change is fully done.
  @discardableResult
  public mutating func finishPush(
    _ opID: UUID, sentStamp: Date, sentUpdatedAt: Date?, sentFile: FileEdit, sentPath: String?
  ) -> Bool {
    guard let i = outbox.firstIndex(where: { $0.id == opID }) else { return true }
    if outbox[i].updatedAt == sentStamp {
      outbox.remove(at: i)
      return true
    }
    outbox[i].baseUpdatedAt = sentUpdatedAt
    outbox[i].isCreate = false
    outbox[i].serverFilePath = sentPath
    if outbox[i].file == sentFile { outbox[i].file = .keep }
    outbox[i].fileUploaded = false
    return false
  }

  public mutating func recordFileUploaded(_ opID: UUID) {
    if let i = outbox.firstIndex(where: { $0.id == opID }) { outbox[i].fileUploaded = true }
  }

  /// A push failed. Temporary problems are retried up to `maxAttempts` times; anything
  /// else goes straight to "failed" for the user to look at.
  public mutating func markFailed(
    _ opID: UUID, message: String, transient: Bool, maxAttempts: Int = 5
  ) {
    guard let i = outbox.firstIndex(where: { $0.id == opID }) else { return }
    outbox[i].attempts += 1
    outbox[i].lastError = message
    outbox[i].status = transient && outbox[i].attempts < maxAttempts ? .pending : .failed
  }

  // MARK: Resolving problems (the user's choices)

  public mutating func retry(_ opID: UUID) {
    guard let i = outbox.firstIndex(where: { $0.id == opID }), outbox[i].status == .failed else {
      return
    }
    outbox[i].status = .pending
    outbox[i].attempts = 0
    outbox[i].lastError = nil
  }

  public mutating func retryAllFailed() {
    for op in outbox where op.status == .failed { retry(op.id) }
  }

  /// Conflict: send my version anyway.
  public mutating func keepMine(_ opID: UUID) {
    guard let i = outbox.firstIndex(where: { $0.id == opID }), outbox[i].status == .conflict else {
      return
    }
    if let conflict = outbox[i].conflict {
      if conflict.serverDeleted {
        outbox[i].isCreate = true
        outbox[i].baseUpdatedAt = nil
        outbox[i].serverFilePath = nil
      } else {
        outbox[i].baseUpdatedAt = conflict.serverUpdatedAt
        outbox[i].serverFilePath = serverFilePath(in: conflict.serverSnapshot, kind: outbox[i].kind)
      }
    }
    outbox[i].conflict = nil
    outbox[i].status = .pending
    outbox[i].attempts = 0
    outbox[i].lastError = nil
  }

  /// Conflict: forget my change and take what the server has.
  @discardableResult
  public mutating func useServer(_ opID: UUID) -> StateEffects {
    guard let i = outbox.firstIndex(where: { $0.id == opID }) else { return StateEffects() }
    let op = outbox.remove(at: i)
    var effects = StateEffects()
    if case .replace(let name, _) = op.file { effects.droppedPendingFiles.append(name) }
    let snapshot = op.conflict?.serverSnapshot
    switch op.kind {
    case .certification:
      effects.merge(adopt(snapshot, id: op.entityId, path: \.certifications))
    case .course:
      effects.merge(adopt(snapshot, id: op.entityId, path: \.courses))
    }
    return effects
  }

  /// Failed: give up on my change and put the record back as it was.
  @discardableResult
  public mutating func discard(_ opID: UUID) -> StateEffects {
    guard let i = outbox.firstIndex(where: { $0.id == opID }) else { return StateEffects() }
    let op = outbox.remove(at: i)
    var effects = StateEffects()
    if case .replace(let name, _) = op.file { effects.droppedPendingFiles.append(name) }
    switch op.kind {
    case .certification:
      effects.merge(adopt(op.original, id: op.entityId, path: \.certifications))
    case .course:
      effects.merge(adopt(op.original, id: op.entityId, path: \.courses))
    }
    return effects
  }

  /// Puts `snapshot` (JSON) in place of the local record, or removes the record when
  /// there is no snapshot.
  private mutating func adopt<T: SyncEntity>(
    _ snapshot: Data?, id: String, path: WritableKeyPath<LocalState, [T]>
  ) -> StateEffects {
    var effects = StateEffects()
    if let snapshot, let entity = try? JSONDecoder().decode(T.self, from: snapshot) {
      if let at = self[keyPath: path].firstIndex(where: { $0.id == id }) {
        self[keyPath: path][at] = entity
      } else {
        self[keyPath: path].append(entity)
      }
    } else if let at = self[keyPath: path].firstIndex(where: { $0.id == id }) {
      self[keyPath: path].remove(at: at)
      effects.removedEntities.append(EntityRef(kind: T.kind, id: id))
    }
    return effects
  }

  private func serverFilePath(in snapshot: Data?, kind: EntityKind) -> String? {
    guard let snapshot else { return nil }
    switch kind {
    case .certification: return (try? JSONDecoder().decode(Certification.self, from: snapshot))?.pdfPath
    case .course: return (try? JSONDecoder().decode(Course.self, from: snapshot))?.filePath
    }
  }
}

extension Date {
  /// The value the server will store: it only keeps milliseconds.
  var roundedToMillis: Date {
    Date(timeIntervalSince1970: (timeIntervalSince1970 * 1000).rounded(.down) / 1000)
  }

  func isSame(as other: Date) -> Bool { abs(timeIntervalSince(other)) < 0.002 }
}
