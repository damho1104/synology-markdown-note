import Foundation
import Testing
@testable import NoteCore
@testable import SynologyNote

@Suite @MainActor struct TrashManagementTests {
    @Test func permanentlyDeletesConfirmedTrashOnNASAndPurgesLocalHistoryAndStalePulls() async throws {
        let f = try await ProductionFixture.make(); defer { f.close() }
        let store = try makeStore(f)
        defer { store.uploadTask?.cancel(); store.uploadLoop?.cancel() }
        let asset = try await store.attachments.importData(Data("delete me".utf8), name: "file.txt")
        var draft = NoteRecord(title: "휴지통 테스트", notebookID: "book", markdown: "[파일](\(asset.reference))")
        draft.isTrashed = true; draft.attachments = [asset]
        let saved = try await store.repository.save(draft)
        await store.pushPendingUploads()
        let session = try #require(await store.session(for: saved.id))
        let before = session.note
        try await deleteConfirmed(session.id, in: store)
        #expect(try await f.client.notes().isEmpty)
        #expect(try await store.repository.note(id: saved.id) == nil)
        #expect(try await store.repository.revisions(noteID: saved.id).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: await store.attachments.url(for: asset).path))
        try await store.repository.observeRemote(before)
        #expect(try await store.repository.note(id: saved.id) == nil)
        await #expect(throws: RepositoryError.self) { _ = try await store.repository.save(before) }
        #expect(f.server.deleteCount() == 1)
    }

    @Test func lostDeleteReceiptConfirmsAbsenceWithoutRepeatingDelete() async throws {
        let f = try await ProductionFixture.make(); defer { f.close() }
        let store = try makeStore(f)
        defer { store.uploadTask?.cancel(); store.uploadLoop?.cancel() }
        var draft = NoteRecord(notebookID: "book", markdown: "trash"); draft.isTrashed = true
        let saved = try await store.repository.save(draft)
        await store.pushPendingUploads()
        let session = try #require(await store.session(for: saved.id))
        f.server.loseNextDeleteResponse()
        try await deleteConfirmed(session.id, in: store)
        #expect(try await store.repository.note(id: saved.id) == nil)
        #expect(f.server.deleteCount() == 1)
    }

    @Test func activeNoteCannotBePermanentlyDeleted() async throws {
        let f = try await ProductionFixture.make(); defer { f.close() }
        var draft = try await f.repo.save(NoteRecord(notebookID: "book", markdown: "keep"))
        await f.coordinator.push(); draft = try #require(try await f.repo.note(id: draft.id))
        await #expect(throws: NoteStationError.self) { try await f.client.permanentlyDeleteNote(noteID: draft.remoteID!, baseVersion: draft.serverVersion!) }
        #expect(f.server.deleteCount() == 0)
    }

    @Test func unsuccessfulNASReadbackPreservesLocalNoteAndHistory() async throws {
        let f = try await ProductionFixture.make(); defer { f.close() }
        let store = try makeStore(f)
        defer { store.uploadTask?.cancel(); store.uploadLoop?.cancel() }
        var draft = NoteRecord(notebookID: "book", markdown: "keep until confirmed"); draft.isTrashed = true
        let saved = try await store.repository.save(draft)
        await store.pushPendingUploads()
        let session = try #require(await store.session(for: saved.id))
        f.server.keepNoteOnNextDelete()
        await #expect(throws: NoteStationError.invalidResponse) { try await deleteConfirmed(session.id, in: store) }
        #expect(try await store.repository.note(id: saved.id) != nil)
        #expect(try await !store.repository.revisions(noteID: saved.id).isEmpty)
        #expect(store.sessions[saved.id] === session)
    }

    @Test func sharedAttachmentCacheSurvivesPurgingAnotherNotesHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try NoteRepository(directory: root)
        let asset = NoteAttachment(name: "shared", filename: "shared.bin", sha256: "hash", byteCount: 1)
        var a = NoteRecord(notebookID: "book"); a.remoteID = "trash"; a.isTrashed = true; a.attachments = [asset]
        a = try await repo.save(a, enqueue: false)
        var b = NoteRecord(notebookID: "book"); b.attachments = [asset]
        b = try await repo.save(b, enqueue: false)
        b.attachments = []; _ = try await repo.save(b, enqueue: false)
        #expect(try await repo.purgeConfirmedTrash(noteID: a.id, remoteID: "trash").isEmpty)
        #expect(try await !repo.revisions(noteID: b.id).isEmpty)
    }

    @Test func deletesHeldLocalDraftAndCancelsItsUpload() async throws {
        let f = try await ProductionFixture.make(); defer { f.close() }
        let store = try makeStore(f)
        let saved = try await store.repository.save(NoteRecord(notebookID: "book", markdown: "local draft"))
        try await store.repository.fail(noteID: saved.id, message: "Local validation failed")
        try await store.reload()
        let session = try #require(await store.session(for: saved.id))
        #expect(store.canDeleteHeldLocalDraft(session))
        try await store.deleteHeldLocalDraft(noteID: saved.id)
        #expect(try await store.repository.note(id: saved.id) == nil)
        #expect(try await store.repository.pendingOperations().isEmpty)
        await store.pushPendingUploads()
        #expect(try await f.client.notes().isEmpty)
        await #expect(throws: RepositoryError.self) { _ = try await store.repository.save(saved) }
    }

    @Test func deletesHeldNoteOnceNASConfirmsItIsInTrash() async throws {
        let f = try await ProductionFixture.make(); defer { f.close() }
        let store = try makeStore(f)
        var draft = NoteRecord(notebookID: "book", markdown: "trash"); draft.isTrashed = true
        let saved = try await store.repository.save(draft)
        await store.pushPendingUploads()
        let uploaded = try #require(try await store.repository.note(id: saved.id))
        _ = try await store.repository.save(uploaded)
        try await store.repository.fail(noteID: saved.id, message: "NAS check failed")
        let session = try #require(await store.session(for: saved.id))
        #expect(store.canPermanentlyDelete(session.note))
        try await deleteConfirmed(session.id, in: store)
        #expect(try await store.repository.pendingOperations().isEmpty)
        #expect(try await store.repository.note(id: saved.id) == nil)
        #expect(try await f.client.notes().isEmpty)
    }

    @Test(arguments: [false, true])
    func individualDeletePurgesANoteMissingFromTheNASList(unavailable: Bool) async throws {
        let f = try await ProductionFixture.make(); defer { f.close() }
        let store = try makeStore(f)
        defer { store.uploadTask?.cancel(); store.uploadLoop?.cancel() }
        var note = NoteRecord(notebookID: "book", markdown: "cached trash")
        note.remoteID = "missing"; note.isTrashed = true
        if unavailable { f.server.reportUnavailableForMissingNotes() }
        let saved = try await store.repository.save(note, enqueue: false)

        try await deleteConfirmed(saved.id, in: store)

        #expect(try await store.repository.note(id: saved.id) == nil)
        #expect(try await store.repository.isPermanentlyDeleted(remoteID: "missing") == !unavailable)
        #expect(f.server.permanentDeleteRequestCount() == 0)
    }

    @Test func emptyTrashCountsNASAndLocalDeletesAndKeepsAListed1033Note() async throws {
        let f = try await ProductionFixture.make(); defer { f.close() }
        let store = try makeStore(f)
        defer { store.uploadTask?.cancel(); store.uploadLoop?.cancel() }
        var trash = NoteRecord(notebookID: "book", markdown: "trash"); trash.isTrashed = true
        let listed = try await store.repository.save(trash)
        trash.id = UUID()
        let remote = try await store.repository.save(trash)
        await store.pushPendingUploads()
        let listedNote = try #require(try await store.repository.note(id: listed.id))
        let listedID = try #require(listedNote.remoteID)
        f.server.rejectReads(for: listedID)
        f.server.reportUnavailableForMissingNotes()
        trash.id = UUID(); trash.remoteID = "missing"; trash.serverVersion = "v1"
        let missing = try await store.repository.save(trash, enqueue: false)
        trash.id = UUID(); trash.remoteID = nil; trash.serverVersion = nil
        let local = try await store.repository.save(trash, enqueue: false)

        let result = try await emptyConfirmedTrash([listed.id, remote.id, missing.id, local.id, missing.id], in: store)

        #expect(result.deletedOnNAS == 1)
        #expect(result.deletedLocally == 2)
        #expect(result.remaining == 1)
        #expect(try await store.repository.note(id: listed.id) != nil)
        #expect(try await store.repository.note(id: remote.id) == nil)
        #expect(try await store.repository.note(id: missing.id) == nil)
        #expect(try await store.repository.note(id: local.id) == nil)
        #expect(try await f.client.notes().map(\.id) == [listedID])
        #expect(f.server.permanentDeleteRequestCount() == 1)
    }

    @Test(arguments: [false, true])
    func localOnlyConfirmationPreservesANoteThatGainedANASID(bulk: Bool) async throws {
        let f = try await ProductionFixture.make(); defer { f.close() }
        let store = try makeStore(f)
        defer { store.uploadTask?.cancel(); store.uploadLoop?.cancel() }
        var note = NoteRecord(notebookID: "book", markdown: "identifies later")
        note.isTrashed = true
        let confirmed = try await store.repository.save(note)
        #expect(confirmed.remoteID == nil)

        await store.pushPendingUploads()
        #expect(try await store.repository.note(id: confirmed.id)?.remoteID != nil)

        if bulk {
            let result = try await store.emptyTrash(noteIDs: [confirmed.id], confirmedRemoteIDs: [:])
            #expect(result.remaining == 1)
        } else {
            await #expect(throws: NoteStationError.versionConflict) {
                try await store.permanentlyDelete(noteID: confirmed.id, confirmedRemoteID: confirmed.remoteID)
            }
        }
        #expect(try await store.repository.note(id: confirmed.id) != nil)
        #expect(f.server.permanentDeleteRequestCount() == 0)
    }

    @Test func shiftingPagesDoNotAuthorizePurgingAnUnavailableNote() async throws {
        let f = try await ProductionFixture.make(); defer { f.close() }
        let store = try makeStore(f)
        defer { store.uploadTask?.cancel(); store.uploadLoop?.cancel() }
        var note = NoteRecord(notebookID: "book", markdown: "preserve the cached note")
        note.isTrashed = true
        let saved = try await store.repository.save(note)
        await store.pushPendingUploads()
        let current = try #require(try await store.repository.note(id: saved.id))
        let remoteID = try #require(current.remoteID)
        _ = try await store.repository.save(current)
        f.server.rejectReads(for: remoteID)
        f.server.shiftTargetBetweenListPages(remoteID)
        let history = try await store.repository.revisions(noteID: saved.id).count
        #expect(history > 0)

        let result = try await emptyConfirmedTrash([saved.id], in: store)

        #expect(result.remaining == 1)
        #expect(result.deletedLocally == 0)
        #expect(try await store.repository.note(id: saved.id) != nil)
        #expect(try await store.repository.revisions(noteID: saved.id).count == history)
        #expect(try await store.repository.pendingOperations().contains { $0.noteID == saved.id })
        #expect(f.server.permanentDeleteRequestCount() == 0)
    }

    @Test func incompleteListPreservesLocalCopyAfter1033() async throws {
        let f = try await ProductionFixture.make(); defer { f.close() }
        let store = try makeStore(f)
        defer { store.uploadTask?.cancel(); store.uploadLoop?.cancel() }
        var note = NoteRecord(notebookID: "book", markdown: "cached trash")
        note.remoteID = "missing"; note.serverVersion = "v1"; note.isTrashed = true
        let saved = try await store.repository.save(note, enqueue: false)
        f.server.reportUnavailableForMissingNotes()
        f.server.returnIncompleteNoteList()

        let result = try await emptyConfirmedTrash([saved.id], in: store)

        #expect(result.remaining == 1)
        #expect(result.deletedLocally == 0)
        #expect(try await store.repository.note(id: saved.id) != nil)
        #expect(f.server.permanentDeleteRequestCount() == 0)
    }

    @Test func inFlightCreateDoesNotQualifyAsLocalOnly() async throws {
        let f = try await ProductionFixture.make(); defer { f.close() }
        let store = try makeStore(f)
        var draft = NoteRecord(notebookID: "book", markdown: "uncertain create"); draft.isTrashed = true
        let saved = try await store.repository.save(draft)
        let operation = try #require(try await store.repository.pendingOperations().first)
        try await store.repository.beginSync(SyncAttempt(operation: operation, note: saved, html: "", source: Data()))
        try await store.repository.fail(noteID: saved.id, message: "Missing create receipt", uncertain: true)
        try await store.reload()
        let session = try #require(await store.session(for: saved.id))
        #expect(!store.canDeleteHeldLocalDraft(session))
        await #expect(throws: TrashDeletionError.nasUnverified) {
            try await store.deleteHeldLocalDraft(noteID: saved.id)
        }
        #expect(try await store.repository.note(id: saved.id) != nil)
    }

    @Test func rejectedNASDeletePreservesBothCopies() async throws {
        let f = try await ProductionFixture.make(); defer { f.close() }
        let store = try makeStore(f)
        defer { store.uploadTask?.cancel(); store.uploadLoop?.cancel() }
        var draft = NoteRecord(notebookID: "book", markdown: "keep remote"); draft.isTrashed = true
        let saved = try await store.repository.save(draft)
        await store.pushPendingUploads()
        let session = try #require(await store.session(for: saved.id))
        let remoteID = try #require(session.note.remoteID)
        f.server.rejectPermanentDelete(for: remoteID)
        await #expect(throws: TrashDeletionError.nasUnverified) { try await deleteConfirmed(session.id, in: store) }
        #expect(try await store.repository.note(id: session.id) != nil)
        #expect(try await f.client.notes().contains { $0.id == remoteID && $0.isTrashed })
        #expect(f.server.deleteCount() == 0)
    }

    @Test func localTrashCannotPurgeNoteThatIsStillActiveOnNAS() async throws {
        let f = try await ProductionFixture.make(); defer { f.close() }
        let store = try makeStore(f)
        defer { store.uploadTask?.cancel(); store.uploadLoop?.cancel() }
        let saved = try await store.repository.save(NoteRecord(notebookID: "book", markdown: "active on NAS"))
        await store.pushPendingUploads()
        var local = try #require(try await store.repository.note(id: saved.id))
        local.isTrashed = true
        _ = try await store.repository.save(local)
        let result = try await emptyConfirmedTrash([saved.id], in: store)
        #expect(result.deletedOnNAS == 0 && result.deletedLocally == 0)
        #expect(result.remaining == 1)
        #expect(try await store.repository.note(id: saved.id)?.isTrashed == true)
        #expect(try await f.client.notes().contains { $0.id == local.remoteID && !$0.isTrashed })
        #expect(f.server.deleteCount() == 0)
    }

    @Test func retryConfirmsAnAlreadyDeletedNoteByIDWithoutSendingDeleteAgain() async throws {
        let f = try await ProductionFixture.make(); defer { f.close() }
        let store = try makeStore(f)
        defer { store.uploadTask?.cancel(); store.uploadLoop?.cancel() }
        var draft = NoteRecord(notebookID: "book", markdown: "trashed"); draft.isTrashed = true
        let saved = try await store.repository.save(draft)
        await store.pushPendingUploads()
        f.server.failNextDeleteReadback()
        let first = try await emptyConfirmedTrash([saved.id], in: store)
        #expect(first.deletedOnNAS == 0 && first.deletedLocally == 0)
        #expect(first.remaining == 1)
        #expect(try await store.repository.note(id: saved.id) != nil)
        let second = try await emptyConfirmedTrash([saved.id], in: store)
        #expect(second.deletedOnNAS == 0 && second.deletedLocally == 1)
        #expect(second.remaining == 0)
        #expect(try await store.repository.note(id: saved.id) == nil)
        #expect(f.server.deleteCount() == 1)
    }

    @Test func newerListingDoesNotAuthorizeDeletingAnUnreviewedBodyVersion() async throws {
        let f = try await ProductionFixture.make(); defer { f.close() }
        let store = try makeStore(f)
        defer { store.uploadTask?.cancel(); store.uploadLoop?.cancel() }
        var draft = NoteRecord(notebookID: "book", markdown: "trashed"); draft.isTrashed = true
        let saved = try await store.repository.save(draft)
        await store.pushPendingUploads()
        var note = try #require(try await store.repository.note(id: saved.id))
        let id = try #require(note.remoteID)
        f.server.addExternalAttachment(to: id)
        let remote = try await f.client.fetch(noteID: id)
        note.listedVersion = remote.summary.version
        try await store.repository.observeRemote(note)
        await #expect(throws: NoteStationError.versionConflict) {
            try await deleteConfirmed(saved.id, in: store)
        }
        #expect(f.server.deleteCount() == 0)
        #expect(try await store.repository.note(id: saved.id) != nil)
    }

    @Test func staleHoldCannotDeleteDraftWhoseUploadReturnedToPending() async throws {
        let f = try await ProductionFixture.make(); defer { f.close() }
        let store = try makeStore(f)
        defer { store.uploadTask?.cancel(); store.uploadLoop?.cancel() }
        let saved = try await store.repository.save(NoteRecord(notebookID: "book", markdown: "preserve"))
        try await store.repository.fail(noteID: saved.id, message: "temporary error")
        try await store.reload()
        let session = try #require(await store.session(for: saved.id))
        #expect(store.canDeleteHeldLocalDraft(session))
        try await store.repository.restoreRetryableAfterNotApplied(noteID: saved.id)
        await #expect(throws: RepositoryError.self) {
            try await store.deleteHeldLocalDraft(noteID: saved.id)
        }
        #expect(try await store.repository.note(id: saved.id) != nil)
        #expect(try await store.repository.pendingOperations().first?.state == .pending)
    }

    @Test func nestedMissingErrorCannotConfirmTheExactTargetIsGone() async throws {
        let f = try await ProductionFixture.make(); defer { f.close() }
        let store = try makeStore(f)
        defer { store.uploadTask?.cancel(); store.uploadLoop?.cancel() }
        var draft = NoteRecord(notebookID: "book", markdown: "keep me"); draft.isTrashed = true
        let saved = try await store.repository.save(draft)
        await store.pushPendingUploads()
        f.server.keepNoteWithNestedMissingReadback()
        await #expect(throws: NoteStationError.invalidResponse) {
            try await deleteConfirmed(saved.id, in: store)
        }
        #expect(try await store.repository.note(id: saved.id) != nil)
        #expect(try await f.client.notes().count == 1)
    }

    @Test(arguments: [nil, false] as [Bool?])
    func onlyFallsBackOnMissingRecycleInDetail(detailRecycle: Bool?) async throws {
        let f = try await ProductionFixture.make(); defer { f.close() }
        let store = try makeStore(f)
        defer { store.uploadTask?.cancel(); store.uploadLoop?.cancel() }
        var draft = NoteRecord(notebookID: "book", markdown: "trashed"); draft.isTrashed = true
        let saved = try await store.repository.save(draft)
        await store.pushPendingUploads()
        let note = try #require(try await store.repository.note(id: saved.id))
        let remoteID = try #require(note.remoteID)
        f.server.overrideRecycleInDetail(for: remoteID, value: detailRecycle)
        let result = try await emptyConfirmedTrash([saved.id], in: store)
        #expect(result.deletedOnNAS == (detailRecycle == nil ? 1 : 0))
        #expect(f.server.deleteCount() == (detailRecycle == nil ? 1 : 0))
    }

    @Test(arguments: [false, true])
    func unavailableReadbackRequiresAcknowledgedDelete(lostReceipt: Bool) async throws {
        let f = try await ProductionFixture.make(); defer { f.close() }
        let store = try makeStore(f)
        defer { store.uploadTask?.cancel(); store.uploadLoop?.cancel() }
        f.server.reportUnavailableForMissingNotes()
        var draft = NoteRecord(notebookID: "book", markdown: "QA"); draft.isTrashed = true
        let saved = try await store.repository.save(draft)
        await store.pushPendingUploads()
        if lostReceipt { f.server.loseNextDeleteResponse() }
        let result = try await emptyConfirmedTrash([saved.id], in: store)
        #expect(result.deletedOnNAS == (lostReceipt ? 0 : 1))
        #expect((try await store.repository.note(id: saved.id) != nil) == lostReceipt)
        #expect(try await f.client.notes().isEmpty)
        #expect(f.server.deleteCount() == 1)
    }

    private func deleteConfirmed(_ id: UUID, in store: LibraryStore) async throws {
        let note = try await store.repository.note(id: id)
        try await store.permanentlyDelete(noteID: id, confirmedRemoteID: note?.remoteID)
    }

    private func emptyConfirmedTrash(_ ids: [UUID], in store: LibraryStore) async throws -> TrashDeletionResult {
        var confirmedRemoteIDs: [UUID: String] = [:]
        for id in ids {
            confirmedRemoteIDs[id] = try await store.repository.note(id: id)?.remoteID
        }
        return try await store.emptyTrash(noteIDs: ids, confirmedRemoteIDs: confirmedRemoteIDs)
    }

    private func makeStore(_ f: ProductionFixture) throws -> LibraryStore {
        let store = try LibraryStore(root: f.root.appendingPathComponent("app"), profile: ConnectionProfile(server: "https://\(f.server.host)", username: "test", keepOffline: false), preferences: UserDefaults(suiteName: UUID().uuidString)!)
        store.client = f.client; store.isConnected = true
        try store.configureUploads()
        return store
    }
}
