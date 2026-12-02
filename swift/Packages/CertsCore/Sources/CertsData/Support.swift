import CertsCore
import Foundation

public enum CertsLog {
  public static func debug(_ message: String) {
    #if DEBUG
      print("CertificationsTracker: \(message)")
    #endif
  }

  public static func error(_ message: String, _ error: Error? = nil) {
    if let error {
      print("CertificationsTracker error: \(message): \(error)")
    } else {
      print("CertificationsTracker error: \(message)")
    }
  }
}

/// True when the failure means the server could not be reached.
public func isOfflineError(_ error: Error) -> Bool {
  if let url = error as? URLError, offlineCodes.contains(url.code) { return true }
  let ns = error as NSError
  if ns.domain == NSURLErrorDomain, offlineCodes.contains(URLError.Code(rawValue: ns.code)) { return true }
  if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? Error { return isOfflineError(underlying) }
  let text = String(describing: error).lowercased()
  return text.contains("authretryablefetch") || text.contains("network connection")
}

private let offlineCodes: Set<URLError.Code> = [
  .notConnectedToInternet, .timedOut, .cannotFindHost, .cannotConnectToHost,
  .networkConnectionLost, .dnsLookupFailed, .dataNotAllowed, .internationalRoamingOff,
  .callIsActive, .secureConnectionFailed, .serverCertificateUntrusted, .cannotLoadFromNetwork,
]

/// How a request to the server went wrong. This is what tells the sync engine whether to
/// wait for the network, try again soon, or hand the problem to the user.
public enum RemoteError: Error, Sendable, Equatable {
  /// The server couldn't be reached. Nothing is wrong with the change itself.
  case offline
  /// A temporary problem on the server's side (busy, restarting). Worth retrying.
  case transient(String)
  /// The server said no (not allowed, invalid data, …). Retrying won't help as it is.
  case rejected(String)

  public var message: String {
    switch self {
    case .offline: "No connection"
    case .transient(let m), .rejected(let m): m
    }
  }
}

/// Everything the sync engine needs from the server. `CertsRepository` is the real one;
/// the tests use a fake.
public protocol CertsRemote: Sendable {
  func fetchCertifications() async throws -> [Certification]
  func fetchCourses() async throws -> [Course]
  func upsert(_ certification: Certification) async throws
  func upsert(_ course: Course) async throws
  func softDelete(kind: EntityKind, id: String) async throws
  func upload(path: String, data: Data, contentType: String) async throws
  func removeFile(path: String) async throws
  func download(path: String) async throws -> Data
}
