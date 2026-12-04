import CertsCore
import Foundation
import Supabase

public struct CertsConfig: Sendable {
  public var url: URL
  public var anonKey: String

  public init(url: URL, anonKey: String) {
    self.url = url
    self.anonKey = anonKey
  }

  public static func fromBundle(_ bundle: Bundle = .main) -> CertsConfig? {
    guard let path = bundle.path(forResource: "CertsConfig", ofType: "plist"),
      let dict = NSDictionary(contentsOfFile: path) as? [String: String],
      let raw = dict["SUPABASE_URL"], let url = URL(string: raw),
      let key = dict["SUPABASE_ANON_KEY"], !key.isEmpty, !raw.contains("xxxx")
    else { return nil }
    return CertsConfig(url: url, anonKey: key)
  }
}

public enum CertsError: LocalizedError {
  case notSignedIn
  case notConfigured

  public var errorDescription: String? {
    switch self {
    case .notSignedIn: "Not signed in"
    case .notConfigured: "Danny Certifications isn't configured"
    }
  }
}

/// What the user did to a certification's PDF in the editor.
public enum PDFChange: Sendable {
  case keep
  case replace(Data)
  case remove
}

/// What the user did to a course's attached file (PDF, JPEG or PNG) in the editor.
public enum CourseFileChange: Sendable {
  case keep
  /// `fileExtension` is "pdf", "jpg" or "png".
  case replace(Data, fileExtension: String)
  case remove
}

/// The server side: sign-in, the two tables and the private `cert-pdfs` bucket.
/// It only talks to the network. Remembering data and queuing changes is `LocalStore`
/// and `SyncEngine`. Every failure is reported as a `RemoteError`.
public final class CertsRepository: CertsRemote, Sendable {
  public let client: SupabaseClient

  static let table = "cert_certifications"
  static let coursesTable = "cert_courses"
  static let pdfBucket = "cert-pdfs"
  private static let pageSize = 500

  public init(config: CertsConfig) {
    client = SupabaseClient(
      supabaseURL: config.url,
      supabaseKey: config.anonKey,
      options: SupabaseClientOptions(
        auth: .init(
          storage: KeychainLocalStorage(service: "io.github.danny270793.certificationstracker.auth"),
          emitLocalSessionAsInitialSession: true
        )
      )
    )
  }

  public var userId: String? { client.auth.currentUser?.id.uuidString.lowercased() }
  public var email: String? { client.auth.currentUser?.email }
  public var hasSession: Bool { client.auth.currentSession != nil }

  private func requireUser() throws -> String {
    guard let userId else { throw RemoteError.rejected("You are signed out. Sign in again to sync.") }
    return userId
  }

  // MARK: Session

  public func signIn(email: String, password: String) async throws {
    CertsLog.debug("signIn")
    try await client.auth.signIn(email: email, password: password)
  }

  public func signOut() async throws {
    try await client.auth.signOut()
  }

  public func updateEmail(_ email: String) async throws {
    try await client.auth.update(user: UserAttributes(email: email))
  }

  public func updatePassword(_ password: String) async throws {
    try await client.auth.update(user: UserAttributes(password: password))
  }

  // MARK: CertsRemote

  public func fetchCertifications() async throws -> [Certification] {
    try await fetchAll(Self.table)
  }

  public func fetchCourses() async throws -> [Course] {
    try await fetchAll(Self.coursesTable)
  }

  /// Every live record, in pages so a big table never hits the server's row limit.
  private func fetchAll<T: Decodable & Sendable>(_ table: String) async throws -> [T] {
    do {
      _ = try requireUser()
      var all: [T] = []
      var from = 0
      while true {
        let page: [T] = try await client.from(table).select()
          .is("deletedAt", value: nil).order("id")
          .range(from: from, to: from + Self.pageSize - 1)
          .execute().value
        all += page
        if page.count < Self.pageSize { return all }
        from += Self.pageSize
      }
    } catch {
      throw Self.map(error)
    }
  }

  public func upsert(_ certification: Certification) async throws {
    do {
      let user = try requireUser()
      try await client.from(Self.table).upsert(CertificationWrite(certification, userId: user)).execute()
    } catch {
      throw Self.map(error)
    }
  }

  public func upsert(_ course: Course) async throws {
    do {
      let user = try requireUser()
      try await client.from(Self.coursesTable).upsert(CourseWrite(course, userId: user)).execute()
    } catch {
      throw Self.map(error)
    }
  }

  public func softDelete(kind: EntityKind, id: String) async throws {
    do {
      _ = try requireUser()
      let now = CertsJSON.formatTimestamp(.now)
      try await client.from(kind == .certification ? Self.table : Self.coursesTable)
        .update(SoftDelete(deletedAt: now, updatedAt: now))
        .eq("id", value: id).execute()
    } catch {
      throw Self.map(error)
    }
  }

  public func upload(path: String, data: Data, contentType: String) async throws {
    do {
      try await client.storage.from(Self.pdfBucket).upload(
        path, data: data, options: FileOptions(contentType: contentType, upsert: true))
    } catch {
      throw Self.map(error)
    }
  }

  public func removeFile(path: String) async throws {
    do {
      try await client.storage.from(Self.pdfBucket).remove(paths: [path])
    } catch {
      throw Self.map(error)
    }
  }

  public func download(path: String) async throws -> Data {
    do {
      return try await client.storage.from(Self.pdfBucket).download(path: path)
    } catch {
      throw Self.map(error)
    }
  }

  // MARK: Errors

  /// Sorts a failure into "can't reach the server", "try again later" or "the server said no".
  static func map(_ error: Error) -> RemoteError {
    if let remote = error as? RemoteError { return remote }
    if isOfflineError(error) { return .offline }
    func byStatus(_ status: Int?, _ message: String) -> RemoteError {
      guard let status else { return .rejected(message) }
      if status >= 500 || status == 429 || status == 408 { return .transient(message) }
      return .rejected(message)
    }
    if let e = error as? PostgrestError {
      let code = e.code ?? ""
      if code.hasPrefix("08") || code.hasPrefix("53") || code.hasPrefix("57") || code == "PGRST000"
        || code == "PGRST001" || code == "PGRST002"
      {
        return .transient(e.message)
      }
      if code == "PGRST301" || code == "PGRST303" {
        return .rejected("Your session expired. Sign in again to sync.")
      }
      return .rejected(e.message)
    }
    if let e = error as? StorageError { return byStatus(e.statusCode.flatMap(Int.init), e.message) }
    if let e = error as? HTTPError { return byStatus(e.response.statusCode, e.localizedDescription) }
    if error is URLError { return .transient(error.localizedDescription) }
    return .rejected(error.localizedDescription)
  }
}

private struct SoftDelete: Encodable {
  var deletedAt: String
  var updatedAt: String
}

/// The columns the app writes. `createdAt` stays the database default.
private struct CertificationWrite: Encodable {
  var id: String
  var userId: String
  var name: String
  var provider: String
  var code: String?
  var earnDate: String
  var expirationDate: String?
  var verificationUrl: String?
  var tags: [String]
  var pdfPath: String?
  var price: Double
  var updatedAt: String
  var deletedAt: String?

  init(_ cert: Certification, userId: String) {
    id = cert.id
    self.userId = userId
    name = cert.name.trimmingCharacters(in: .whitespacesAndNewlines)
    provider = cert.provider.trimmingCharacters(in: .whitespacesAndNewlines)
    code = Certification.normalizedCode(cert.code)
    earnDate = CertsJSON.formatDay(cert.earnDate)
    expirationDate = cert.expirationDate.map(CertsJSON.formatDay)
    let link = cert.verificationLink?.trimmingCharacters(in: .whitespacesAndNewlines)
    verificationUrl = (link?.isEmpty ?? true) ? nil : link
    tags = TagTools.normalized(cert.tags)
    pdfPath = cert.pdfPath
    price = cert.price
    updatedAt = CertsJSON.formatTimestamp(cert.updatedAt)
    deletedAt = nil
  }

  enum CodingKeys: String, CodingKey {
    case id, userId, name, provider, code, earnDate, expirationDate, verificationUrl, tags, pdfPath, price, updatedAt, deletedAt
  }

  /// Writes explicit nulls so an upsert can clear a field.
  func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(id, forKey: .id)
    try c.encode(userId, forKey: .userId)
    try c.encode(name, forKey: .name)
    try c.encode(provider, forKey: .provider)
    try c.encode(code, forKey: .code)
    try c.encode(earnDate, forKey: .earnDate)
    try c.encode(expirationDate, forKey: .expirationDate)
    try c.encode(verificationUrl, forKey: .verificationUrl)
    try c.encode(tags, forKey: .tags)
    try c.encode(pdfPath, forKey: .pdfPath)
    try c.encode(price, forKey: .price)
    try c.encode(updatedAt, forKey: .updatedAt)
    try c.encode(deletedAt, forKey: .deletedAt)
  }
}

/// The columns the app writes for a course. `createdAt` stays the database default.
private struct CourseWrite: Encodable {
  var id: String
  var userId: String
  var name: String
  var provider: String
  var price: Double
  var earnDate: String
  var hours: Double
  var tags: [String]
  var filePath: String?
  var updatedAt: String
  var deletedAt: String?

  init(_ course: Course, userId: String) {
    id = course.id
    self.userId = userId
    name = course.name.trimmingCharacters(in: .whitespacesAndNewlines)
    provider = course.provider.trimmingCharacters(in: .whitespacesAndNewlines)
    price = course.price
    earnDate = CertsJSON.formatDay(course.earnDate)
    hours = course.hours
    tags = TagTools.normalized(course.tags)
    filePath = course.filePath
    updatedAt = CertsJSON.formatTimestamp(course.updatedAt)
    deletedAt = nil
  }

  enum CodingKeys: String, CodingKey {
    case id, userId, name, provider, price, earnDate, hours, tags, filePath, updatedAt, deletedAt
  }

  /// Writes explicit nulls so an upsert can clear the file.
  func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(id, forKey: .id)
    try c.encode(userId, forKey: .userId)
    try c.encode(name, forKey: .name)
    try c.encode(provider, forKey: .provider)
    try c.encode(price, forKey: .price)
    try c.encode(earnDate, forKey: .earnDate)
    try c.encode(hours, forKey: .hours)
    try c.encode(tags, forKey: .tags)
    try c.encode(filePath, forKey: .filePath)
    try c.encode(updatedAt, forKey: .updatedAt)
    try c.encode(deletedAt, forKey: .deletedAt)
  }
}
