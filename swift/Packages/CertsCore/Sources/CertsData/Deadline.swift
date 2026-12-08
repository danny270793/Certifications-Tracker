import CertsCore
import Foundation

/// How long the sync engine waits for the server before it gives up on one request.
/// A server that is slow or never answers must not freeze the sync: the app keeps
/// working from the device and the change stays queued for the next run.
public struct SyncTimeouts: Sendable, Equatable {
  /// Downloading the lists of records.
  public var pull: Duration
  /// Sending one record (or deleting it).
  public var write: Duration
  /// Uploading or downloading a file.
  public var file: Duration

  public init(pull: Duration = .seconds(20), write: Duration = .seconds(20), file: Duration = .seconds(90)) {
    self.pull = pull
    self.write = write
    self.file = file
  }
}

/// Runs [operation] and gives up after [limit] with `RemoteError.offline`, which the engine
/// treats as "can't reach the server right now": nothing is lost, it tries again later.
/// The operation is cancelled when the time runs out (URLSession requests honor that).
func withDeadline<T: Sendable>(
  _ limit: Duration, _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
  try await withThrowingTaskGroup(of: T.self) { group in
    group.addTask { try await operation() }
    group.addTask {
      try await Task.sleep(for: limit)
      throw RemoteError.offline
    }
    defer { group.cancelAll() }
    guard let first = try await group.next() else { throw RemoteError.offline }
    return first
  }
}
