import Foundation

/// The kinds of records the app keeps in sync.
public enum EntityKind: String, Codable, Sendable, CaseIterable {
  case certification
  case course
}

/// A record that can be edited offline and synced later.
public protocol SyncEntity: Identifiable, Codable, Sendable, Equatable where ID == String {
  static var kind: EntityKind { get }
  /// When the record was last changed. The server stores the value the app sends.
  var updatedAt: Date { get set }
  /// Path of the attached file in Storage, nil when there is none.
  var remoteFilePath: String? { get set }
  /// Short name shown in the sync screen.
  var syncTitle: String { get }
  /// Where the attached file will live once uploaded.
  static func remotePath(user: String, id: String, fileExtension: String) -> String
}

extension Certification: SyncEntity {
  public static var kind: EntityKind { .certification }
  public var remoteFilePath: String? {
    get { pdfPath }
    set { pdfPath = newValue }
  }
  public var syncTitle: String { name }
  public static func remotePath(user: String, id: String, fileExtension: String) -> String {
    RemotePath.certification(user: user, id: id)
  }
}

extension Course: SyncEntity {
  public static var kind: EntityKind { .course }
  public var remoteFilePath: String? {
    get { filePath }
    set { filePath = newValue }
  }
  public var syncTitle: String { name }
  public static func remotePath(user: String, id: String, fileExtension: String) -> String {
    RemotePath.course(user: user, id: id, fileExtension: fileExtension)
  }
}

/// Where files live in the `cert-pdfs` bucket. The path only depends on the record,
/// so it is known before the file is uploaded.
public enum RemotePath {
  public static func certification(user: String, id: String) -> String { "\(user)/\(id).pdf" }

  public static func course(user: String, id: String, fileExtension: String) -> String {
    "\(user)/courses/\(id).\(normalized(fileExtension))"
  }

  /// "jpeg" and "JPG" both become "jpg"; anything unknown is treated as a PDF.
  public static func normalized(_ fileExtension: String) -> String {
    switch fileExtension.lowercased() {
    case "jpg", "jpeg": "jpg"
    case "png": "png"
    default: "pdf"
    }
  }

  public static func contentType(forExtension fileExtension: String) -> String {
    switch normalized(fileExtension) {
    case "jpg": "image/jpeg"
    case "png": "image/png"
    default: "application/pdf"
    }
  }
}
