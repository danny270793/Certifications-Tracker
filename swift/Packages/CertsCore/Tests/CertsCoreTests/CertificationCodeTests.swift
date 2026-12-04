import Foundation
import Testing

@testable import CertsCore

private let when = Date(timeIntervalSince1970: 1_800_000_000)

private func decode(_ extra: String) throws -> Certification {
  let json = """
    {"id":"c1","name":"Azure Data Scientist","provider":"Microsoft","earnDate":"2026-01-15",
     "expirationDate":null,"verificationUrl":null,"tags":[],"pdfPath":null,"price":0,
     "createdAt":"2026-01-15T10:00:00Z","updatedAt":"2026-01-15T10:00:00Z"\(extra)}
    """
  return try JSONDecoder().decode(Certification.self, from: Data(json.utf8))
}

@Suite struct CertificationCodeTests {
  @Test func aCodeIsUpperCasedAndTidied() {
    #expect(Certification.normalizedCode("dp-100") == "DP-100")
    #expect(Certification.normalizedCode("  az   900 ") == "AZ 900")
  }

  @Test func emptyOrBlankMeansNoCode() {
    #expect(Certification.normalizedCode("") == nil)
    #expect(Certification.normalizedCode("   ") == nil)
    #expect(Certification.normalizedCode(nil) == nil)
  }

  @Test func theInitializerNormalizesToo() {
    #expect(Certification(name: "x", provider: "y", code: " dp-100 ", earnDate: when).code == "DP-100")
    #expect(Certification(name: "x", provider: "y", earnDate: when).code == nil)
  }

  @Test func recordsSavedBeforeTheFieldExistedHaveNoCode() throws {
    #expect(try decode("").code == nil)
  }

  @Test func nullAndBlankReadAsNoCode() throws {
    #expect(try decode(#","code":null"#).code == nil)
    #expect(try decode(#","code":"  ""#).code == nil)
  }

  @Test func theCodeIsReadFromTheServerRow() throws {
    #expect(try decode(#","code":"dp-100""#).code == "DP-100")
  }

  @Test func theCodeTravelsAsNullSoClearingItWorks() throws {
    let data = try JSONEncoder().encode(Certification(name: "x", provider: "y", earnDate: when))
    let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(object.keys.contains("code"))
    #expect(object["code"] is NSNull)
    let with = try JSONEncoder().encode(Certification(name: "x", provider: "y", code: "AZ-900", earnDate: when))
    #expect((try JSONSerialization.jsonObject(with: with) as? [String: Any])?["code"] as? String == "AZ-900")
  }

  @Test func theCodeIsSearchable() {
    let list = [
      Certification(name: "Azure Data Scientist", provider: "Microsoft", code: "DP-100", earnDate: when),
      Certification(name: "Azure Fundamentals", provider: "Microsoft", code: "AZ-900", earnDate: when),
      Certification(name: "No code here", provider: "Other", earnDate: when),
    ]
    #expect(list.matching("dp-100").map(\.code) == ["DP-100"])
    #expect(list.matching("dp").count == 1)
    // Every word must match, anywhere in the name, provider, code or tags.
    #expect(list.matching("microsoft az-9").map(\.code) == ["AZ-900"])
  }

  @Test func aCodeSurvivesTheDeviceCopy() throws {
    let cert = Certification(name: "x", provider: "y", code: "AZ-900", earnDate: when)
    let back = try JSONDecoder().decode(Certification.self, from: JSONEncoder().encode(cert))
    #expect(back.code == "AZ-900")
  }
}
