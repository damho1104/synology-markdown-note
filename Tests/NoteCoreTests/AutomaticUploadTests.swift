import CryptoKit
import Foundation
import Testing
@testable import NoteCore
@testable import SynologyNote

@Suite @MainActor struct AutomaticUploadTests {
    @Test func syncHoldShowsOnlyProblemNotesAndKeepsTrashAccessible() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root, profile: ConnectionProfile())
        let repo = store.repository
        let note = try await repo.save(NoteRecord(title: "Ordinary pending", notebookID: "book"))
        let draft = try await repo.save(NoteRecord(title: "Local draft", notebookID: "book", mode: .original))
        try await repo.fail(noteID: draft.id, message: SyncError.invalidBlocks.localizedDescription, invalidRevision: draft.revision)
        let uncertain = try await repo.save(NoteRecord(title: "Readback", notebookID: "book"))
        try await repo.fail(noteID: uncertain.id, message: SyncError.verificationFailed.localizedDescription, uncertain: true)
        var trash = NoteRecord(title: "Trash conflict", notebookID: "book")
        trash.isTrashed = true
        trash = try await repo.save(trash)
        try await repo.recordConflict(noteID: trash.id, snapshot: SyncRemoteSnapshot(
            remoteID: "remote-trash", version: "v2", html: "<p>Server</p>", source: nil))
        try await store.reload()

        #expect(Set(store.filtered(.syncHold).map(\.id)) == [draft.id, uncertain.id, trash.id])
        #expect(store.syncHolds.count == 3)
        #expect(store.syncHolds[note.id] == nil)
        #expect(store.syncHolds[uncertain.id]?.state == .uncertain)
        #expect(await store.session(for: trash.id)?.note.isTrashed == true)

        try await repo.acknowledge(noteID: uncertain.id, revision: uncertain.revision, serverVersion: "v2")
        try await store.reload()
        #expect(Set(store.filtered(.syncHold).map(\.id)) == [draft.id, trash.id])
    }

    @Test func retryHeldUploadOnlySendsTheSelectedNote() async throws {
        let f = try await ProductionFixture.make(); defer { f.close() }
        let store = try makeStore(f)
        defer { store.uploadLoop?.cancel(); store.uploadTask?.cancel(); store.offlineTask?.cancel() }
        let first = try await store.repository.save(NoteRecord(title: "Retry", notebookID: "book", markdown: "First"))
        let second = try await store.repository.save(NoteRecord(title: "Keep pending", notebookID: "book", markdown: "Second"))
        for note in [first, second] {
            try await store.repository.fail(noteID: note.id, message: "Transient failure")
        }
        try await store.reload()
        await store.retryHeldUpload(noteID: first.id)

        #expect(f.server.counts().creates == 1)
        #expect(try await store.repository.note(id: first.id)?.syncState == .synced)
        #expect(store.syncHolds[first.id] == nil)
        #expect(store.syncHolds[second.id]?.state == .failed)
        #expect(store.syncHolds[second.id]?.attempts == 1)
    }

    @Test func keepTrashedDraftLocallyClearsItsQueueAndPreservesTheNote() async throws {
        let f = try await ProductionFixture.make(); defer { f.close() }
        let store = try makeStore(f)
        defer { store.uploadLoop?.cancel(); store.uploadTask?.cancel(); store.offlineTask?.cancel() }
        let html = "<p>Only on this Mac</p>"
        var draft = NoteRecord(title: "Trashed draft", notebookID: "book", mode: .original)
        draft.originalHTML = html; draft.isTrashed = true
        draft = try await store.repository.save(draft)
        try await store.repository.fail(noteID: draft.id, message: SyncError.invalidBlocks.localizedDescription, invalidRevision: draft.revision)
        try await store.reload()
        let session = try #require(await store.session(for: draft.id))
        #expect(store.canKeepTrashedDraftLocally(session))
        await store.keepTrashedDraftLocally(session)
        await store.pushPendingUploads()
        await store.pushPendingUploads()

        let saved = try #require(try await store.repository.note(id: draft.id))
        #expect(saved.isTrashed && saved.originalHTML == html && saved.syncState == .local)
        #expect(saved.notebookID == Notebook.localOnlyID)
        #expect(store.filtered(.trash).map(\.id) == [draft.id])
        #expect(store.syncHolds[draft.id] == nil)
        #expect(try await store.repository.pendingOperations().isEmpty)
        #expect(try await f.client.notebooks().map(\.id) == ["book"])
        #expect(f.server.counts().creates == 0)
    }

    @Test func convertHeldDraftPreservesOriginalRevisionAndQueuesMarkdown() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root, profile: ConnectionProfile(server: "https://test.invalid", username: "test"))
        let html = "<p>Preserve the original draft</p>"
        var draft = NoteRecord(title: "Draft", notebookID: "book", mode: .original)
        draft.originalHTML = html
        draft = try await store.repository.save(draft)
        try await store.repository.fail(noteID: draft.id, message: SyncError.invalidBlocks.localizedDescription, invalidRevision: draft.revision)
        try await store.reload()
        let session = try #require(await store.session(for: draft.id))
        #expect(store.canConvertHeldDraft(session))
        await store.convertHeldDraft(session)

        let saved = try #require(try await store.repository.note(id: draft.id))
        #expect(saved.mode == .markdown && saved.markdown.contains("Preserve the original draft"))
        #expect(try await store.repository.pendingOperations().first?.state == .pending)
        #expect(try await store.repository.revisions(noteID: draft.id).contains { $0.note.mode == .original && $0.note.originalHTML == html })
    }

    @Test func useServerConflictKeepsVerifiedTrashAndTagsWithoutWritingNAS() async throws {
        let f = try await ProductionFixture.make(); defer { f.close() }
        let store = try makeStore(f)
        defer { store.uploadLoop?.cancel(); store.uploadTask?.cancel(); store.offlineTask?.cancel() }
        let html = "<p>Same body</p>"
        let receipt = try await f.client.applyWrite(NoteStationWrite(title: "Verify tags", notebookID: "book", html: html))
        try await f.client.setTrashed(noteID: receipt.objectID, trashed: true)
        let remote = try await f.client.fetch(noteID: receipt.objectID)
        var note = NoteRecord(title: remote.summary.title, notebookID: "book", mode: .original)
        note.remoteID = receipt.objectID; note.serverVersion = receipt.version
        note.originalHTML = html; note.baseHTML = html; note.hasRemoteContent = true
        note.tags = ["Local tag"]
        note = try await store.repository.save(note)
        try await store.repository.recordConflict(noteID: note.id,
            snapshot: SyncRemoteSnapshot(remoteID: receipt.objectID, version: remote.summary.version, html: html, source: nil))
        try await store.reload()
        let session = try #require(await store.session(for: note.id))
        let writes = f.server.counts().sets

        #expect(await store.useServerConflict(session))
        #expect(f.server.counts().sets == writes)
        let saved = try #require(try await store.repository.note(id: note.id))
        #expect(saved.tags.isEmpty && saved.isTrashed && saved.notebookID == "book")
        #expect(store.syncHolds[note.id] == nil)
        #expect(try await store.repository.revisions(noteID: note.id).contains { $0.note.tags == ["Local tag"] })
    }

    @Test func lateUploadRefreshCannotReplaceNewerSavedEditorRevision() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root, profile: ConnectionProfile())
        var stale = NoteRecord(markdown: "old text"); stale.revision = 1
        var latest = stale; latest.revision = 2; latest.markdown = "new text already saved"
        let session = EditorSession(note: latest, workspaceGeneration: 0)
        session.editGeneration = 2; session.savedGeneration = 2
        store.integrateUploadedRecord(stale, into: session, expectedEditGeneration: 2, expectedSavedGeneration: 1)
        #expect(session.note.markdown == "new text already saved")
        #expect(session.note.revision == 2)
    }
    @Test func editingSchedulesUploadAndUpdatesOpenSessionAfterConfirmation() async throws {
        let f = try await ProductionFixture.make(); defer { f.close() }
        let store = try makeStore(f)
        defer { store.uploadLoop?.cancel(); store.uploadTask?.cancel() }
        let id = try #require(await store.newNote(notebookID: "book"))
        let session = try #require(await store.session(for: id))
        store.edit(session) { $0.markdown = "# 자동 저장된 변경" }
        // Await the scheduled work instead of racing CI's other MainActor tests
        // against an arbitrary six-second polling window. Do not push manually:
        // this test must still prove that editing schedules the upload itself.
        for _ in 0..<10 {
            await session.saveTask?.value
            await store.uploadTask?.value
            if session.note.syncState == .synced { break }
            // A save/upload can replace the task we just awaited. Follow the
            // newly scheduled task rather than treating the old task as idle.
            await Task.yield()
        }
        #expect(session.note.syncState == .synced)
        #expect(session.note.remoteID != nil)
        #expect(session.note.markdown == "# 자동 저장된 변경")
        #expect(f.server.counts().creates == 1)
        #expect(try await store.repository.pendingOperations().isEmpty)
        store.edit(session) { $0.markdown += "\n\n다시 편집한 내용" }
        await store.flush()
        for _ in 0..<10 {
            await store.uploadTask?.value
            if session.note.syncState == .synced { break }
            await Task.yield()
        }
        let remoteID = try #require(session.note.remoteID)
        let remote = try await f.client.fetch(noteID: remoteID)
        #expect(remote.html.contains("다시 편집한 내용"))
        #expect(session.note.syncState == .synced)
        #expect(f.server.counts().creates == 1)
    }

    @Test func freshInstallRequiresNASInsteadOfCreatingLocalWorkspace() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root, profile: ConnectionProfile())
        await store.load()
        #expect(store.notebooks.isEmpty && store.summaries.isEmpty)
        #expect(!store.canCreateNotes)
        #expect(await store.newNote() == nil)
        #expect(try await store.repository.pendingOperations().isEmpty)
    }

    @Test func offlineNewNotesUseCachedNASNotebookAndQueueForReconnect() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root, profile: ConnectionProfile(server: "https://example.invalid", username: "user"))
        try await store.repository.setNotebooks([Notebook(id: "local-old", name: "old"), Notebook(id: "nas-book", name: "NAS")])
        await store.load()
        let id = try #require(await store.newNote())
        #expect(try await store.repository.note(id: id)?.notebookID == "nas-book")
        #expect(try await store.repository.note(id: id)?.syncState == .pending)
        #expect(!store.isConnected)
    }

    @Test func legacyDisabledPreferenceCannotPreventPendingUploadsAfterReconnect() async throws {
        let f = try await ProductionFixture.make(); defer { f.close() }
        let data = try JSONSerialization.data(withJSONObject: ["server": "https://\(f.server.host)", "username": "test", "autoUpload": false, "keepOffline": false])
        let profile = try JSONDecoder().decode(ConnectionProfile.self, from: data)
        let store = try LibraryStore(root: f.root.appendingPathComponent("reconnect"), profile: profile, preferences: UserDefaults(suiteName: UUID().uuidString)!)
        store.credentialAccess = NASCredentialAccess(load: { _ in nil }, save: { _, _, _ in })
        store.clientFactory = { url, allowed in NoteStationClient(baseURL: url, session: f.server.session, allowsValidatedWrites: allowed) }
        defer { store.uploadLoop?.cancel(); store.uploadTask?.cancel(); store.refreshTask?.cancel(); store.offlineTask?.cancel() }
        let id = try #require(await store.newNote(notebookID: "book"))
        #expect(f.server.counts().creates == 0)
        await store.connect(profile: profile, password: "test")
        #expect(store.isConnected)
        #expect(store.client?.capabilities.supportsWrites == true)
        for _ in 0..<60 {
            if try await store.repository.note(id: id)?.syncState == .synced { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(try await store.repository.note(id: id)?.syncState == .synced)
        #expect(f.server.counts().creates == 1)
        #expect(try await store.repository.pendingOperations().isEmpty)
        let persisted = try #require(store.preferences.data(forKey: "connectionProfile"))
        let settings = try #require(JSONSerialization.jsonObject(with: persisted) as? [String: Any])
        #expect(settings["autoUpload"] == nil)
    }

    @Test func legacyLocalNotebookIsCreatedOnNASAndItsNoteAndAttachmentUploadAutomatically() async throws {
        let f = try await ProductionFixture.make(); defer { f.close() }
        let store = try makeStore(f)
        defer { store.uploadLoop?.cancel(); store.uploadTask?.cancel(); store.offlineTask?.cancel() }
        try await store.repository.setNotebooks([Notebook(id: "local-markdown", name: "markdown")])
        let asset = try await store.attachments.importData(Data("attachment".utf8), name: "test.txt")
        var draft = NoteRecord(title: "Test", notebookID: "local-markdown", markdown: "# 제목\n- 안녕?\n\n[파일](\(asset.reference))")
        draft.attachments = [asset]
        let saved = try await store.repository.save(draft, enqueue: false)
        let session = try #require(await store.session(for: saved.id))
        await store.pushPendingUploads()
        let uploaded = try #require(try await store.repository.note(id: saved.id))
        let remoteID = try #require(uploaded.remoteID)
        let remote = try await f.client.fetch(noteID: remoteID)
        #expect(uploaded.syncState == .synced && remote.html.contains("안녕?"))
        #expect(session.note.notebookID == uploaded.notebookID && uploaded.notebookID != "local-markdown")
        #expect(try await f.client.notebooks().contains { $0.id == uploaded.notebookID && $0.name == "markdown" })
        #expect(try await store.attachments.verifiedData(for: uploaded.attachments[0]) == Data("attachment".utf8))
        await store.pushPendingUploads()
        #expect(f.server.counts().creates == 1)
        #expect(try await store.repository.pendingOperations().isEmpty)
    }

    @Test func unverifiedLegacyNotebookDoesNotBlockNASNoteAndAttachmentUpload() async throws {
        let fixture = try await ProductionFixture.make()
        defer { fixture.close() }
        let store = try makeStore(fixture)
        defer { store.uploadLoop?.cancel(); store.uploadTask?.cancel(); store.offlineTask?.cancel() }

        let localID = "local"
        let key = SHA256.hash(data: Data(localID.utf8)).map { String(format: "%02x", $0) }.joined()
        let journal = store.root.appendingPathComponent(store.profile.storageKey)
            .appendingPathComponent("notebook-migration").appendingPathComponent(key)
        try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: true)
        let receipt = journal.appendingPathComponent("notebook-create-pending.json")
        let receiptData = try JSONEncoder().encode(["name": "Old title", "objectID": "book"])
        try receiptData.write(to: receipt)
        let local = try await store.repository.save(NoteRecord(notebookID: localID, markdown: "Local draft"), enqueue: false)
        let asset = try await store.attachments.importData(Data("attachment".utf8), name: "test.txt")
        var note = NoteRecord(notebookID: "book", markdown: "[File](\(asset.reference))")
        note.attachments = [asset]
        let pending = try await store.repository.save(note)

        await store.pushPendingUploads()

        let uploaded = try #require(try await store.repository.note(id: pending.id))
        #expect(uploaded.syncState == .synced)
        #expect(uploaded.attachments.first?.remoteID != nil)
        #expect(try await store.repository.note(id: local.id)?.notebookID == localID)
        #expect(try Data(contentsOf: receipt) == receiptData)
        #expect(store.connectionError == nil)
        #expect(store.uploadStatus == appText("Local notebook sync is pending. The app checks automatically."))
    }

    @Test func uploadProgressCountsReadyNotesAndKeepsDeferredNotesQueued() async throws {
        actor Progress {
            var updates: [String] = []
            func append(_ processed: Int, _ total: Int) {
                updates.append("\(processed)/\(total)")
            }
        }
        let fixture = try await ProductionFixture.make()
        defer { fixture.close() }
        let store = try makeStore(fixture)
        let deferred = try await store.repository.save(NoteRecord(notebookID: "book", markdown: "Deferred"))
        try await store.repository.fail(noteID: deferred.id, message: "Unverified", uncertain: true)
        _ = try await store.repository.save(NoteRecord(notebookID: "book", markdown: "First"))
        _ = try await store.repository.save(NoteRecord(notebookID: "book", markdown: "Second"))
        let progress = Progress()
        let coordinator = try #require(store.syncCoordinator)

        await coordinator.push { processed, total in
            await progress.append(processed, total)
        }
        try await store.reload()

        #expect(await progress.updates == ["0/2", "1/2", "2/2"])
        #expect(store.pendingUploadCount == 1)
        #expect(store.uploadQueueStatus == appText("Pending uploads: %@", AppLocalization.number(1)))
        #expect(try await store.repository.pendingOperations().map(\.noteID) == [deferred.id])
    }

    @Test func pendingQueueRechecksReadinessAfterBatchStarts() async throws {
        let fixture = try await ProductionFixture.make()
        defer { fixture.close() }
        let first = try await fixture.repo.save(NoteRecord(notebookID: "book", markdown: "First"))
        let deferred = try await fixture.repo.save(NoteRecord(notebookID: "book", markdown: "Deferred"))
        try await fixture.repo.fail(noteID: deferred.id, message: "Temporary failure")

        let error = await fixture.coordinator.push(noteIDs: [first.id, deferred.id]) { processed, total in
            if processed == 0 && total == 1 {
                _ = try? await fixture.repo.save(deferred)
            }
        }

        #expect(error == nil)
        #expect(try await fixture.repo.note(id: deferred.id)?.syncState == .synced)
        #expect(try await fixture.repo.pendingOperations().isEmpty)
    }

    @Test func secondDeviceChecksPublicationWithoutDownloadingStagedUserFiles() async throws {
        let fixture = try await ProductionFixture.make(loseCreate: true)
        defer { fixture.close() }
        let markdown = "# New note from the first device"
        var input = NoteRecord(title: "New note", notebookID: "book", markdown: markdown)
        for name in ["asset.bin", "user-document.md"] {
            input.attachments.append(try await fixture.assets.importData(Data(name.utf8), name: name))
        }
        let draft = try await fixture.repo.save(input)
        await fixture.coordinator.push()
        let staged = try #require(try await fixture.client.notes().first)
        let secondClient = NoteStationClient(baseURL: URL(string: "https://\(fixture.server.host)")!,
                                             session: fixture.server.session, allowsValidatedWrites: true)
        try await secondClient.connect(username: "test", password: "test")
        let profile = ConnectionProfile(server: "https://\(fixture.server.host)", username: "test", keepOffline: false)
        let store = try LibraryStore(root: fixture.root.appendingPathComponent("second-device"), profile: profile)
        store.client = secondClient
        store.isConnected = true
        try await store.repository.observeRemote(LibraryStore.record(from: staged))
        let cached = try #require(try await store.repository.note(remoteID: staged.id))
        let downloadCount = fixture.server.downloadedNames().count
        let session = try #require(await store.session(for: cached.id))
        await store.fetchContent(for: session)

        await store.fetchContent(for: session)
        let stagedDownloads = Array(fixture.server.downloadedNames().dropFirst(downloadCount))
        #expect(stagedDownloads.count >= 2)
        #expect(stagedDownloads.allSatisfy { $0.hasPrefix("synology-note-upload-") })
        #expect(!session.note.hasRemoteContent)
        #expect(session.isWaitingForMarkdownSource)
        #expect(store.connectionError == nil)

        await fixture.coordinator.push()
        #expect(try await fixture.repo.note(id: draft.id)?.syncState == .synced)
        let checking = Task { await store.waitForMarkdownPublication(for: session, initialDelay: .milliseconds(5)) }
        defer { checking.cancel() }
        for _ in 0..<100 where session.isWaitingForMarkdownSource {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(session.note.hasRemoteContent)
        #expect(!session.isWaitingForMarkdownSource)
        #expect(session.note.mode == .markdown)
        #expect(session.note.markdown == markdown)
        #expect(session.note.attachments.contains { $0.name == "asset.bin" })
        #expect(session.note.attachments.contains { $0.name == "user-document.md" })
        #expect(try await store.repository.pendingOperations().isEmpty)
    }

    @Test func openingAndEditingAnIndependentNoteDoesNotWaitForTheUploadBatch() async throws {
        let fixture = try await ProductionFixture.make()
        defer { fixture.close() }
        let store = try makeStore(fixture)
        let receipt = try await fixture.client.createValidationNote(notebookID: "book", title: "Independent",
                                                                    html: "<p>Independent body</p>")
        let summary = try await fixture.client.fetch(noteID: receipt.objectID).summary
        try await store.repository.observeRemote(LibraryStore.record(from: summary))
        let shell = try #require(try await store.repository.note(remoteID: receipt.objectID))
        store.isPushing = true
        let session = try #require(await store.session(for: shell.id, waitForContent: true))
        #expect(session.note.originalHTML.contains("Independent body"))
        store.edit(session) { $0.originalHTML = "<p>Edited during upload</p>" }
        await store.save(session)

        #expect(try await store.repository.note(id: shell.id)?.originalHTML == "<p>Edited during upload</p>")
        #expect(try await store.repository.pendingOperations().map(\.noteID) == [shell.id])
        #expect(store.uploadAgain)
        #expect(store.isPushing)
    }

    @Test func notebookCreateWithoutNASIdentityReportsReviewRatherThanAutomaticConfirmation() async throws {
        let fixture = try await ProductionFixture.make()
        defer { fixture.close() }
        let store = try makeStore(fixture)
        defer { store.uploadLoop?.cancel(); store.uploadTask?.cancel(); store.offlineTask?.cancel() }
        let key = SHA256.hash(data: Data("local".utf8)).map { String(format: "%02x", $0) }.joined()
        let journal = store.root.appendingPathComponent(store.profile.storageKey)
            .appendingPathComponent("notebook-migration").appendingPathComponent(key)
        try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: true)
        try JSONEncoder().encode(["name": "Local notebook"])
            .write(to: journal.appendingPathComponent("notebook-create-pending.json"))
        _ = try await store.repository.save(NoteRecord(notebookID: "local", markdown: "Local"), enqueue: false)
        let independent = try await store.repository.save(NoteRecord(notebookID: "book", markdown: "Independent"))

        await store.pushPendingUploads()

        #expect(store.uploadStatus == NoteStationError.notebookWriteUncertain(objectID: nil).localizedDescription)
        #expect(store.connectionError == nil)
        #expect(try await store.repository.note(id: independent.id)?.syncState == .synced)
    }

    @Test func batchFailureShowsUploadDetailsWithoutMarkingConnectionFailed() async throws {
        let fixture = try await ProductionFixture.make()
        defer { fixture.close() }
        let store = try makeStore(fixture)
        defer { store.uploadLoop?.cancel(); store.uploadTask?.cancel(); store.offlineTask?.cancel() }
        let key = SHA256.hash(data: Data("local".utf8)).map { String(format: "%02x", $0) }.joined()
        let directory = store.root.appendingPathComponent(store.profile.storageKey)
            .appendingPathComponent("notebook-migration").appendingPathComponent(key)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let receipt = directory.appendingPathComponent("notebook-create-pending.json")
        try Data("invalid receipt".utf8).write(to: receipt)
        _ = try await store.repository.save(NoteRecord(notebookID: "local", markdown: "Local"), enqueue: false)

        await store.pushPendingUploads()

        #expect(store.uploadError != nil)
        #expect(store.uploadStatus == appText("NAS Upload Needs Review"))
        #expect(store.connectionError == nil)
        #expect(store.isConnected)

        try FileManager.default.removeItem(at: receipt)
        await store.pushPendingUploads()
        #expect(store.uploadError == nil)
    }

    @Test func notebookDeletionMovesConfirmedNotesToServerTrashAndPreservesCachedCopy() async throws {
        let f = try await ProductionFixture.make(); defer { f.close() }
        let store = try makeStore(f)
        defer { store.uploadLoop?.cancel(); store.uploadTask?.cancel(); store.offlineTask?.cancel() }
        try await store.repository.setNotebooks([Notebook(id: "book", name: "NAS")])
        let id = try #require(await store.newNote(notebookID: "book"))
        await store.pushPendingUploads()
        store.uploadTask?.cancel()
        let before = try #require(try await store.repository.note(id: id))
        let remoteID = try #require(before.remoteID)
        // Finish a scheduled upload before testing deletion's idle-state guard.
        // Cancellation alone does not wait for an already running upload.
        await store.uploadTask?.value
        try await store.deleteNotebook(id: "book")
        #expect(try await f.client.fetch(noteID: remoteID).summary.isTrashed)
        #expect(try await store.repository.note(id: id)?.isTrashed == true)
        #expect(!store.notebooks.contains { $0.id == "book" })
        #expect(try await store.repository.pendingOperations().isEmpty)
    }

    @Test func failedTransportProducesPersistentDiagnosticCode() async throws {
        let f = try await ProductionFixture.make(loseCreate: true); defer { f.close() }
        let store = try makeStore(f)
        defer { store.uploadLoop?.cancel(); store.uploadTask?.cancel(); store.offlineTask?.cancel() }
        _ = try #require(await store.newNote(notebookID: "book"))
        await store.pushPendingUploads()
        let text = try String(contentsOf: store.logDirectory.appendingPathComponent("app.jsonl"), encoding: .utf8)
        #expect(text.contains("upload.failed"))
        #expect(text.contains("error_code") && text.contains("transport"))
        #expect(!text.contains("synthetic-sid"))
    }

    @Test func openingOwnUnconfirmedUploadDefersToSyncJournalInsteadOfRemoteMerge() async throws {
        let f = try await ProductionFixture.make(); defer { f.close() }
        f.server.normalizeCodeBlocksOnWrite(damageContent: true)
        let store = try makeStore(f)
        defer { store.uploadLoop?.cancel(); store.uploadTask?.cancel(); store.offlineTask?.cancel() }
        let note = try await store.repository.save(NoteRecord(notebookID: "book", markdown: "```mermaid\nA --> B[Preview]\n```"))
        await store.pushPendingUploads()
        let session = try #require(await store.session(for: note.id))
        let reads = f.server.readCount()
        await store.fetchContent(for: session)
        #expect(f.server.readCount() == reads)
        #expect(session.note.syncState == .failed && session.note.conflictHTML == nil)
        #expect(session.note.markdown == note.markdown)
    }

    private func makeStore(_ f: ProductionFixture) throws -> LibraryStore {
        let profile = ConnectionProfile(server: "https://\(f.server.host)", username: "test")
        let store = try LibraryStore(root: f.root.appendingPathComponent("app"), profile: profile, preferences: UserDefaults(suiteName: UUID().uuidString)!)
        store.client = f.client; store.isConnected = true
        try store.configureUploads()
        return store
    }
}
