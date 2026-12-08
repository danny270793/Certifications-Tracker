import CertsCore
import Foundation

/// Keeps everything the app shows on the device: the records, the queue of changes waiting
/// for the server, the files waiting to be uploaded and the files already downloaded.
/// It is the source of truth for the UI, so the app works the same with or without network.
///
/// Layout, one folder per signed-in user:
/// ```
/// <Application Support>/certifications_tracker/users/<userId>/
///   state.json      records + outbox, rewritten atomically after every change
///   pending/        files picked by the user that haven't been uploaded yet
///   files/          files downloaded from the server, named after the record's version
/// ```
public actor LocalStore {
  public static let shared = LocalStore()

  private let root: URL
  private var state = LocalState()
  private var user: String?

  public init(root: URL? = nil) {
    if let root {
      self.root = root
    } else {
      let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      self.root = support.appendingPathComponent("certifications_tracker", isDirectory: true)
    }
  }

  // MARK: State

  /// Loads the user's data from the device. Returns what was saved last time, or an empty
  /// state the first time.
  @discardableResult
  public func open(user: String) -> LocalState {
    if self.user == user { return state }
    self.user = user
    let url = stateURL(user)
    if let data = try? Data(contentsOf: url) {
      if let loaded = try? JSONDecoder().decode(LocalState.self, from: data) {
        state = loaded
      } else {
        // Don't lose what is there: keep the unreadable file next to the new one
        let backup = url.deletingLastPathComponent().appendingPathComponent("state.unreadable-\(Int(Date().timeIntervalSince1970)).json")
        try? FileManager.default.moveItem(at: url, to: backup)
        CertsLog.error("state.json could not be read; kept as \(backup.lastPathComponent)")
        state = LocalState(userId: user)
      }
    } else {
      state = LocalState(userId: user)
    }
    state.userId = user
    return state
  }

  public func snapshot() -> LocalState { state }

  /// Reads what was saved for the user, at once and without waiting for the actor.
  /// The app uses it on launch so the first frame already shows the saved data.
  /// Returns nil when nothing readable is saved (first launch).
  public nonisolated func savedState(user: String) -> LocalState? {
    guard let data = try? Data(contentsOf: stateURL(user)),
      var saved = try? JSONDecoder().decode(LocalState.self, from: data)
    else { return nil }
    saved.userId = user
    return saved
  }

  /// Applies a change to the state, saves it, and cleans up the files it left behind.
  @discardableResult
  public func update(_ change: @Sendable (inout LocalState) -> StateEffects) -> LocalState {
    var next = state
    let effects = change(&next)
    state = next
    persist()
    apply(effects)
    return state
  }

  /// Wipes everything saved for the signed-in user (explicit sign-out).
  public func erase() {
    guard let user else { return }
    try? FileManager.default.removeItem(at: userDirectory(user))
    state = LocalState(userId: user)
    self.user = nil
  }

  private func persist() {
    guard let user else { return }
    do {
      try FileManager.default.createDirectory(at: userDirectory(user), withIntermediateDirectories: true)
      let data = try JSONEncoder().encode(state)
      try data.write(to: stateURL(user), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    } catch {
      CertsLog.error("could not save the local state", error)
    }
  }

  // MARK: Files waiting to be uploaded

  /// Keeps a copy of a file the user picked, until it has been uploaded.
  public func savePending(_ data: Data, fileExtension: String) throws -> String {
    let user = try requireUser()
    let name = "\(UUID().uuidString.lowercased()).\(RemotePath.normalized(fileExtension))"
    let dir = pendingDirectory(user)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try data.write(to: dir.appendingPathComponent(name), options: .atomic)
    return name
  }

  public func readPending(_ name: String) throws -> Data {
    try Data(contentsOf: pendingDirectory(try requireUser()).appendingPathComponent(name))
  }

  public func pendingURL(_ name: String) -> URL? {
    guard let user else { return nil }
    let url = pendingDirectory(user).appendingPathComponent(name)
    return FileManager.default.fileExists(atPath: url.path) ? url : nil
  }

  // MARK: Downloaded files

  /// Name of a downloaded file. It includes the record's version, so a file that changed
  /// on another device is fetched again.
  public static func cachedName(_ ref: EntityRef, updatedAt: Date, fileExtension: String) -> String {
    let ms = Int((updatedAt.timeIntervalSince1970 * 1000).rounded())
    return "\(ref.kind.rawValue)-\(ref.id)-\(ms).\(RemotePath.normalized(fileExtension))"
  }

  public func cachedURL(_ ref: EntityRef, updatedAt: Date, fileExtension: String) -> URL? {
    guard let user else { return nil }
    let url = filesDirectory(user).appendingPathComponent(
      Self.cachedName(ref, updatedAt: updatedAt, fileExtension: fileExtension))
    return FileManager.default.fileExists(atPath: url.path) ? url : nil
  }

  @discardableResult
  public func storeCached(
    _ data: Data, _ ref: EntityRef, updatedAt: Date, fileExtension: String
  ) throws -> URL {
    let user = try requireUser()
    let dir = filesDirectory(user)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent(Self.cachedName(ref, updatedAt: updatedAt, fileExtension: fileExtension))
    try data.write(to: url, options: .atomic)
    return url
  }

  /// A file that was just uploaded becomes the downloaded copy, so it isn't fetched again.
  public func adoptPending(
    _ name: String, as ref: EntityRef, updatedAt: Date, fileExtension: String
  ) {
    guard let user else { return }
    let from = pendingDirectory(user).appendingPathComponent(name)
    let dir = filesDirectory(user)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let to = dir.appendingPathComponent(Self.cachedName(ref, updatedAt: updatedAt, fileExtension: fileExtension))
    try? FileManager.default.removeItem(at: to)
    try? FileManager.default.moveItem(at: from, to: to)
  }

  /// Deletes downloaded files that no record needs any more.
  public func pruneCache(keeping names: Set<String>) {
    guard let user else { return }
    let urls = (try? FileManager.default.contentsOfDirectory(at: filesDirectory(user), includingPropertiesForKeys: nil)) ?? []
    for url in urls where !names.contains(url.lastPathComponent) {
      try? FileManager.default.removeItem(at: url)
    }
  }

  public func cachedByteCount() -> Int {
    guard let user else { return 0 }
    let urls = (try? FileManager.default.contentsOfDirectory(at: filesDirectory(user), includingPropertiesForKeys: [.fileSizeKey])) ?? []
    return urls.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
  }

  // MARK: Cleanup after a change

  private func apply(_ effects: StateEffects) {
    guard let user else { return }
    let fm = FileManager.default
    for name in effects.droppedPendingFiles {
      try? fm.removeItem(at: pendingDirectory(user).appendingPathComponent(name))
    }
    let files = filesDirectory(user)
    let existing = (try? fm.contentsOfDirectory(at: files, includingPropertiesForKeys: nil)) ?? []
    for ref in effects.removedEntities + effects.staleFiles {
      for url in existing where url.lastPathComponent.hasPrefix("\(ref.kind.rawValue)-\(ref.id)-") {
        try? fm.removeItem(at: url)
      }
    }
    for move in effects.renamedFiles {
      let prefix = "\(move.ref.kind.rawValue)-\(move.ref.id)-\(Int((move.from.timeIntervalSince1970 * 1000).rounded()))."
      for url in existing where url.lastPathComponent.hasPrefix(prefix) {
        let ext = url.pathExtension
        let target = files.appendingPathComponent(
          Self.cachedName(move.ref, updatedAt: move.to, fileExtension: ext))
        try? fm.removeItem(at: target)
        try? fm.moveItem(at: url, to: target)
      }
    }
  }

  // MARK: Paths

  private func requireUser() throws -> String {
    guard let user else { throw CertsError.notSignedIn }
    return user
  }

  private nonisolated func userDirectory(_ user: String) -> URL {
    root.appendingPathComponent("users", isDirectory: true).appendingPathComponent(user, isDirectory: true)
  }
  private nonisolated func stateURL(_ user: String) -> URL { userDirectory(user).appendingPathComponent("state.json") }
  private func pendingDirectory(_ user: String) -> URL { userDirectory(user).appendingPathComponent("pending", isDirectory: true) }
  private func filesDirectory(_ user: String) -> URL { userDirectory(user).appendingPathComponent("files", isDirectory: true) }
}
