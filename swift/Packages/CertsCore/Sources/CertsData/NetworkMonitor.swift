import Foundation
import Network

public struct NetworkStatus: Sendable, Equatable {
  public var isOnline: Bool
  /// Mobile data or a Personal Hotspot: worth being careful with big downloads.
  public var isExpensive: Bool
}

/// Reports when the device gains or loses its connection.
public final class NetworkMonitor: Sendable {
  public let updates: AsyncStream<NetworkStatus>
  private let monitor: NWPathMonitor

  public init() {
    let (stream, continuation) = AsyncStream.makeStream(of: NetworkStatus.self, bufferingPolicy: .bufferingNewest(1))
    updates = stream
    let monitor = NWPathMonitor()
    monitor.pathUpdateHandler = { path in
      continuation.yield(
        NetworkStatus(isOnline: path.status == .satisfied, isExpensive: path.isExpensive || path.isConstrained))
    }
    monitor.start(queue: DispatchQueue(label: "certifications.network", qos: .utility))
    self.monitor = monitor
    continuation.onTermination = { _ in monitor.cancel() }
  }

  deinit { monitor.cancel() }
}
