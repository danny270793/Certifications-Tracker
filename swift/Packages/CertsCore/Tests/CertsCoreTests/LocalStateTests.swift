import Foundation
import Testing

@testable import CertsCore

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
private func at(_ seconds: Double) -> Date { t0.addingTimeInterval(seconds) }
private func day(_ text: String) -> Date { CertsJSON.parseDay(text)! }

private func cert(_ id: String, _ name: String = "AZ-900", updated: Date = t0, pdf: String? = nil) -> Certification {
  Certification(
    id: id, name: name, provider: "Microsoft", earnDate: day("2024-01-01"), pdfPath: pdf,
    createdAt: t0, updatedAt: updated)
}

private func course(_ id: String, _ name: String = "Go", updated: Date = t0) -> Course {
  Course(id: id, name: name, provider: "Udemy", earnDate: day("2024-01-01"), hours: 5, createdAt: t0, updatedAt: updated)
}

private func state(certs: [Certification] = [], courses: [Course] = []) -> LocalState {
  var s = LocalState(userId: "u1")
  s.certifications = certs
  s.courses = courses
  return s
}

@Suite struct OfflineEditingTests {
  @Test func newRecordShowsUpAtOnceAndQueuesACreate() {
    var s = state()
    s.saveCertification(cert("a"), now: at(10))
    #expect(s.certifications.map(\.id) == ["a"])
    #expect(s.outbox.count == 1)
    let op = s.outbox[0]
    #expect(op.action == .upsert && op.isCreate && op.baseUpdatedAt == nil && op.status == .pending)
    #expect(s.pendingCount == 1 && s.needsAttentionCount == 0)
  }

  @Test func editsToTheSameRecordFoldIntoOneChange() {
    var s = state(certs: [cert("a", "Old")])
    s.saveCertification(cert("a", "Edit 1"), now: at(10))
    s.saveCertification(cert("a", "Edit 2"), now: at(20))
    #expect(s.outbox.count == 1)
    #expect(s.outbox[0].title == "Edit 2")
    // The base stays the server version the first edit started from
    #expect(s.outbox[0].baseUpdatedAt == t0)
    #expect(s.certifications[0].name == "Edit 2")
    #expect(s.certifications[0].updatedAt == at(20))
  }

  @Test func creatingAndDeletingBeforeSyncLeavesNothingToSend() {
    var s = state()
    s.saveCertification(cert("a"), file: .replace(localName: "p1.pdf", fileExtension: "pdf"), now: at(1))
    let effects = s.deleteCertification(id: "a", now: at(2))
    #expect(s.outbox.isEmpty && s.certifications.isEmpty)
    #expect(effects.droppedPendingFiles == ["p1.pdf"])
  }

  @Test func deletingASyncedRecordQueuesADeleteAndHidesIt() {
    var s = state(certs: [cert("a", pdf: "u1/a.pdf")])
    let effects = s.deleteCertification(id: "a", now: at(5))
    #expect(s.certifications.isEmpty)
    #expect(effects.removedEntities == [EntityRef(kind: .certification, id: "a")])
    let op = s.outbox[0]
    #expect(op.action == .delete && !op.isCreate && op.serverFilePath == "u1/a.pdf")
  }

  @Test func editThenDeleteKeepsTheOriginalForUndo() {
    var s = state(certs: [cert("a", "Original")])
    s.saveCertification(cert("a", "Changed"), now: at(1))
    s.deleteCertification(id: "a", now: at(2))
    #expect(s.outbox.count == 1 && s.outbox[0].action == .delete)
    let original = try! JSONDecoder().decode(Certification.self, from: s.outbox[0].original!)
    #expect(original.name == "Original")
  }

  @Test func coursesWorkTheSameWay() {
    var s = state()
    s.saveCourse(course("c"), now: at(1))
    s.saveCourse(course("c", "Go 2"), now: at(2))
    #expect(s.outbox.count == 1 && s.outbox[0].kind == .course)
    s.deleteCourse(id: "c", now: at(3))
    #expect(s.outbox.isEmpty && s.courses.isEmpty)
  }

  @Test func theRecordPointsAtTheFileBeforeItIsUploaded() {
    var s = state()
    s.saveCertification(cert("a"), file: .replace(localName: "x.pdf", fileExtension: "pdf"), now: at(1))
    #expect(s.certifications[0].pdfPath == "u1/a.pdf")
    s.saveCourse(course("c"), file: .replace(localName: "y.jpeg", fileExtension: "jpeg"), now: at(1))
    #expect(s.courses[0].filePath == "u1/courses/c.jpg")
    var edited = s.certifications[0]
    edited.name = "Renamed"
    s.saveCertification(edited, file: .keep, now: at(2))
    #expect(s.certifications[0].pdfPath == "u1/a.pdf")
    s.saveCertification(edited, file: .remove, now: at(3))
    #expect(s.certifications[0].pdfPath == nil)
  }

  @Test func replacingAPendingFileDropsTheOldOne() {
    var s = state()
    s.saveCertification(cert("a"), file: .replace(localName: "one.pdf", fileExtension: "pdf"), now: at(1))
    let effects = s.saveCertification(cert("a"), file: .replace(localName: "two.pdf", fileExtension: "pdf"), now: at(2))
    #expect(effects.droppedPendingFiles == ["one.pdf"])
    #expect(s.outbox[0].file == .replace(localName: "two.pdf", fileExtension: "pdf"))
    let removal = s.saveCertification(cert("a"), file: .remove, now: at(3))
    #expect(removal.droppedPendingFiles == ["two.pdf"])
    #expect(s.outbox[0].file == .remove)
  }
}

@Suite struct ReconcileTests {
  @Test func firstPullFillsAnEmptyDevice() {
    var s = state()
    s.reconcile(certifications: [cert("a"), cert("b")], courses: [course("c")])
    #expect(s.certifications.count == 2 && s.courses.count == 1 && s.outbox.isEmpty)
  }

  @Test func serverChangesReplaceLocalCopiesWithoutPendingEdits() {
    var s = state(certs: [cert("a", "Old")])
    s.reconcile(certifications: [cert("a", "New", updated: at(50))], courses: [])
    #expect(s.certifications[0].name == "New")
  }

  @Test func recordsDeletedElsewhereDisappear() {
    var s = state(certs: [cert("a"), cert("b")])
    let effects = s.reconcile(certifications: [cert("a")], courses: [])
    #expect(s.certifications.map(\.id) == ["a"])
    #expect(effects.removedEntities == [EntityRef(kind: .certification, id: "b")])
  }

  @Test func aRecordCreatedOfflineSurvivesAPullThatDoesNotKnowIt() {
    var s = state(certs: [cert("a")])
    s.saveCertification(cert("new"), now: at(5))
    s.reconcile(certifications: [cert("a")], courses: [])
    #expect(Set(s.certifications.map(\.id)) == ["a", "new"])
    #expect(s.outbox.count == 1 && s.outbox[0].status == .pending)
  }

  @Test func aPendingDeleteIsNotBroughtBackByThePull() {
    var s = state(certs: [cert("a")])
    s.deleteCertification(id: "a", now: at(1))
    s.reconcile(certifications: [cert("a")], courses: [])
    #expect(s.certifications.isEmpty && s.outbox.count == 1)
  }

  @Test func aDeleteTheServerAlreadyHasIsDropped() {
    var s = state(certs: [cert("a")])
    s.deleteCertification(id: "a", now: at(1))
    s.reconcile(certifications: [], courses: [])
    #expect(s.outbox.isEmpty)
  }

  @Test func aServerChangeSinceTheEditBecomesAConflict() {
    var s = state(certs: [cert("a", "Mine-base")])
    s.saveCertification(cert("a", "My edit"), now: at(10))
    s.reconcile(certifications: [cert("a", "Theirs", updated: at(5))], courses: [])
    let op = s.outbox[0]
    #expect(op.status == .conflict && op.conflict?.serverDeleted == false)
    #expect(op.conflict?.serverUpdatedAt == at(5))
    // The local copy still shows my edit
    #expect(s.certifications[0].name == "My edit")
    #expect(s.conflictCount == 1 && s.readyOps.isEmpty)
  }

  @Test func editingARecordTheServerDeletedBecomesAConflict() {
    var s = state(certs: [cert("a")])
    s.saveCertification(cert("a", "Edit"), now: at(10))
    s.reconcile(certifications: [], courses: [])
    #expect(s.outbox[0].status == .conflict && s.outbox[0].conflict?.serverDeleted == true)
    #expect(s.certifications.count == 1)
  }

  @Test func anEditTheServerAlreadyAppliedIsDropped() {
    var s = state(certs: [cert("a")])
    s.saveCertification(cert("a", "Edit"), now: at(10))
    // The earlier attempt reached the server, the app just didn't hear back
    s.reconcile(certifications: [cert("a", "Edit", updated: at(10))], courses: [])
    #expect(s.outbox.isEmpty)
  }

  @Test func aCreateWithAnEquivalentServerRowIsNotAConflict() {
    var s = state()
    s.saveCertification(cert("n"), now: at(10))
    s.reconcile(certifications: [cert("n", updated: at(3))], courses: [])
    #expect(s.outbox[0].status == .pending)
  }
}

@Suite struct ResolvingTests {
  private func conflicted() -> LocalState {
    var s = state(certs: [cert("a", "Base")])
    s.saveCertification(cert("a", "Mine"), now: at(10))
    s.reconcile(certifications: [cert("a", "Theirs", updated: at(5), pdf: "u1/a.pdf")], courses: [])
    return s
  }

  @Test func keepMineSendsMyVersionOverTheirs() {
    var s = conflicted()
    let id = s.outbox[0].id
    s.keepMine(id)
    #expect(s.outbox[0].status == .pending && s.outbox[0].conflict == nil)
    #expect(s.outbox[0].baseUpdatedAt == at(5))
    #expect(s.outbox[0].serverFilePath == "u1/a.pdf")
    #expect(s.certifications[0].name == "Mine")
  }

  @Test func keepMineAfterAServerDeleteRecreatesTheRecord() {
    var s = state(certs: [cert("a")])
    s.saveCertification(cert("a", "Edit"), now: at(10))
    s.reconcile(certifications: [], courses: [])
    s.keepMine(s.outbox[0].id)
    #expect(s.outbox[0].isCreate && s.outbox[0].status == .pending)
  }

  @Test func useServerTakesTheirVersionEvenOffline() {
    var s = conflicted()
    s.useServer(s.outbox[0].id)
    #expect(s.outbox.isEmpty && s.certifications[0].name == "Theirs")
  }

  @Test func useServerAfterAServerDeleteRemovesTheRecord() {
    var s = state(certs: [cert("a")])
    s.saveCertification(cert("a", "Edit"), file: .replace(localName: "f.pdf", fileExtension: "pdf"), now: at(10))
    s.reconcile(certifications: [], courses: [])
    let effects = s.useServer(s.outbox[0].id)
    #expect(s.certifications.isEmpty && s.outbox.isEmpty)
    #expect(effects.droppedPendingFiles == ["f.pdf"])
  }

  @Test func discardPutsTheOriginalBack() {
    var s = state(certs: [cert("a", "Original")])
    s.saveCertification(cert("a", "Changed"), now: at(1))
    s.discard(s.outbox[0].id)
    #expect(s.outbox.isEmpty && s.certifications[0].name == "Original")
  }

  @Test func discardingACreateRemovesTheRecord() {
    var s = state()
    s.saveCertification(cert("n"), now: at(1))
    s.discard(s.outbox[0].id)
    #expect(s.outbox.isEmpty && s.certifications.isEmpty)
  }

  @Test func discardingADeleteBringsTheRecordBack() {
    var s = state(certs: [cert("a", "Keep me")])
    s.deleteCertification(id: "a", now: at(1))
    s.discard(s.outbox[0].id)
    #expect(s.certifications.map(\.name) == ["Keep me"] && s.outbox.isEmpty)
  }
}

@Suite struct PushTests {
  @Test func finishingAPushRemovesTheChange() {
    var s = state()
    s.saveCertification(cert("a"), now: at(1))
    let op = s.outbox[0]
    let done = s.finishPush(op.id, sentStamp: op.updatedAt, sentUpdatedAt: s.certifications[0].updatedAt, sentFile: .keep, sentPath: nil)
    #expect(done && s.outbox.isEmpty)
  }

  @Test func anEditMadeWhileSendingStaysQueuedOnTopOfWhatWasSent() {
    var s = state()
    s.saveCertification(cert("a", "v1"), file: .replace(localName: "f.pdf", fileExtension: "pdf"), now: at(1))
    let sent = s.outbox[0]
    let sentEntity = s.certifications[0]
    // …the network call is in flight, the user edits again
    s.saveCertification(cert("a", "v2"), now: at(2))
    let done = s.finishPush(sent.id, sentStamp: sent.updatedAt, sentUpdatedAt: sentEntity.updatedAt, sentFile: sent.file, sentPath: sentEntity.pdfPath)
    #expect(!done && s.outbox.count == 1)
    let op = s.outbox[0]
    #expect(!op.isCreate && op.baseUpdatedAt == at(1) && op.serverFilePath == "u1/a.pdf")
    // The file was already sent, so the second edit doesn't send it again
    #expect(op.file == .keep && !op.fileUploaded)
    #expect(s.certifications[0].name == "v2")
  }

  @Test func keepingTheFileFollowsTheNewVersionOfTheRecord() {
    var s = state(certs: [cert("a", pdf: "u1/a.pdf")])
    let effects = s.saveCertification(cert("a", "Renamed", pdf: "u1/a.pdf"), file: .keep, now: at(7))
    #expect(effects.renamedFiles == [FileRename(ref: EntityRef(kind: .certification, id: "a"), from: t0, to: at(7))])
    let replaced = s.saveCertification(cert("a", "Again"), file: .remove, now: at(8))
    #expect(replaced.staleFiles == [EntityRef(kind: .certification, id: "a")])
  }
}

@Suite struct FailureTests {
  @Test func temporaryFailuresRetryThenGiveUp() {
    var s = state()
    s.saveCertification(cert("a"), now: at(1))
    let id = s.outbox[0].id
    for _ in 1...4 { s.markFailed(id, message: "server busy", transient: true) }
    #expect(s.outbox[0].status == .pending && s.outbox[0].attempts == 4)
    s.markFailed(id, message: "server busy", transient: true)
    #expect(s.outbox[0].status == .failed && s.outbox[0].lastError == "server busy")
  }

  @Test func rejectionsFailAtOnceAndCanBeRetried() {
    var s = state()
    s.saveCertification(cert("a"), now: at(1))
    let id = s.outbox[0].id
    s.markFailed(id, message: "name can't be empty", transient: false)
    #expect(s.outbox[0].status == .failed && s.failedCount == 1 && s.needsAttentionCount == 1)
    s.retry(id)
    #expect(s.outbox[0].status == .pending && s.outbox[0].lastError == nil && s.outbox[0].attempts == 0)
  }

  @Test func editingAFailedRecordResetsItForAnotherTry() {
    var s = state()
    s.saveCertification(cert("a", ""), now: at(1))
    s.markFailed(s.outbox[0].id, message: "invalid", transient: false)
    s.saveCertification(cert("a", "Fixed"), now: at(2))
    #expect(s.outbox[0].status == .pending && s.outbox[0].lastError == nil)
  }

  @Test func opsAreSentOldestFirst() {
    var s = state()
    s.saveCertification(cert("first"), now: at(1))
    s.saveCourse(course("second"), now: at(2))
    s.saveCertification(cert("third"), now: at(3))
    #expect(s.readyOps.map(\.entityId) == ["first", "second", "third"])
  }

  @Test func theWholeStateSurvivesBeingSavedAndLoaded() throws {
    var s = state(certs: [cert("a")])
    s.saveCertification(cert("a", "Edit"), file: .replace(localName: "f.pdf", fileExtension: "pdf"), now: at(3))
    s.saveCourse(course("c"), now: at(4))
    s.lastSyncAt = at(9)
    let back = try JSONDecoder().decode(LocalState.self, from: try JSONEncoder().encode(s))
    #expect(back == s)
  }
}
