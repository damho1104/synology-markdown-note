import AppKit
import Foundation
import NoteCore

enum TrashDeletionError: LocalizedError {
    case nasUnverified

    var errorDescription: String? {
        appText("The NAS copy could not be verified.")
    }
}

struct TrashDeletionResult {
    var deletedOnNAS = 0
    var deletedLocally = 0
    var remaining = 0
}

extension LibraryStore {
    var canStartTrashDeletion: Bool {
        !isPushing && !isRefreshing && !isManagingStacks && deletingNoteIDs.isEmpty && deletingNotebookIDs.isEmpty
    }

    func canPermanentlyDelete(_ note: NoteRecord) -> Bool {
        canStartTrashDeletion && note.isTrashed
    }

    func canDeleteHeldLocalDraft(_ session: EditorSession) -> Bool {
        session.note.remoteID == nil && syncHolds[session.id]?.state == .failed && !notesWithSyncAttempts.contains(session.id)
    }

    func deleteHeldLocalDraft(noteID: UUID) async throws {
        try await deleteNotes([noteID]) { [self] in
            _ = try await deleteLockedNote(noteID, mode: .heldLocal)
        }
    }

    func emptyTrash(noteIDs: [UUID], confirmedRemoteIDs: [UUID: String]) async throws -> TrashDeletionResult {
        var result = TrashDeletionResult()
        var seen = Set<UUID>()
        let uniqueIDs = noteIDs.filter { seen.insert($0).inserted }
        guard !uniqueIDs.isEmpty else { return result }
        try await deleteNotes(uniqueIDs) { [self] in
            let generation = accountGeneration
            for id in uniqueIDs {
                guard generation == accountGeneration else { throw NoteStationError.connectionChanged }
                do {
                    guard try await repository.note(id: id)?.isTrashed == true else { continue }
                    switch try await deleteLockedNote(id, mode: .trash(confirmedRemoteID: confirmedRemoteIDs[id])) {
                    case .nas: result.deletedOnNAS += 1
                    case .local: result.deletedLocally += 1
                    }
                } catch {
                    result.remaining += 1
                }
            }
        }
        return result
    }

    private enum DeletionMode {
        case trash(confirmedRemoteID: String?)
        case heldLocal
    }
    private enum DeletionLocation { case nas, local }

    func permanentlyDelete(noteID: UUID, confirmedRemoteID: String?) async throws {
        try await deleteNotes([noteID]) { [self] in
            _ = try await deleteLockedNote(noteID, mode: .trash(confirmedRemoteID: confirmedRemoteID))
        }
    }

    private func deleteNotes(_ ids: [UUID], perform: () async throws -> Void) async throws {
        guard canStartTrashDeletion else { throw RepositoryError(message: appText("Wait for sync to finish before deleting notes.")) }
        let account = accountGeneration
        let lockedIDs = Set(ids)
        deletingNoteIDs.formUnion(lockedIDs)
        cancelOfflineDownload()
        defer {
            deletingNoteIDs.subtract(lockedIDs)
            scheduleUpload()
        }
        await flush()
        guard account == accountGeneration else { throw NoteStationError.connectionChanged }
        try await perform()
        guard account == accountGeneration else { throw NoteStationError.connectionChanged }
        try await reload()
    }

    private func deleteLockedNote(_ id: UUID, mode: DeletionMode) async throws -> DeletionLocation {
        let account = accountGeneration, connection = connectionGeneration
        let repo = repository, assets = attachments, transport = uploadTransport
        let session = sessions[id]
        session?.downloadTask?.cancel()
        guard session?.isSaving != true, session?.saveError == nil,
              session?.editGeneration == session?.savedGeneration,
              let note = try await repo.note(id: id) else {
            throw RepositoryError(message: appText("Review pending changes first."))
        }
        let attempt = try await repo.syncAttempts().first { $0.note.id == id }
        guard account == accountGeneration else { throw NoteStationError.connectionChanged }
        let expectedHoldID: UUID?
        switch mode {
        case .heldLocal:
            guard let holdID = syncHolds[id]?.id else { throw RepositoryError(message: appText("Review pending changes first.")) }
            expectedHoldID = holdID
        case .trash(let confirmedRemoteID):
            guard note.isTrashed else {
                throw RepositoryError(message: appText("Only notes in the Trash can be permanently deleted."))
            }
            guard note.remoteID == confirmedRemoteID else { throw NoteStationError.versionConflict }
            expectedHoldID = nil
        }

        logEvent(.noteDeleteRequested, noteID: id)
        do {
            let unused: [NoteAttachment]
            let location: DeletionLocation
            if case .trash = mode, let remoteID = note.remoteID {
                guard let client, isConnected else { throw NoteStationError.notConnected }
                let outcome = try await client.permanentlyDeleteNote(noteID: remoteID, baseVersion: note.serverVersion ?? note.listedVersion)
                guard account == accountGeneration, connection == connectionGeneration, self.client === client else {
                    throw NoteStationError.connectionChanged
                }
                switch outcome {
                case .deletedOnNAS, .alreadyAbsent:
                    unused = try await repo.purgeConfirmedTrash(noteID: id, remoteID: remoteID, revision: note.revision)
                    location = outcome == .deletedOnNAS ? .nas : .local
                case .unavailableOnNAS:
                    unused = try await repo.purgeLocalDraft(noteID: id, revision: note.revision, allowUnverifiedTrash: true)
                    location = .local
                }
            } else {
                unused = try await repo.purgeLocalDraft(noteID: id, revision: note.revision, expectedHoldID: expectedHoldID)
                location = .local
            }
            if let attempt { await transport?.finish(operationID: attempt.operation.id) }
            for file in unused {
                do { try await assets.removeUnreferencedCache(file) }
                catch { logEvent(.noteDeleteCacheFailed, noteID: id, error: error) }
            }
            guard account == accountGeneration else { throw NoteStationError.connectionChanged }
            if let session {
                session.downloadTask?.cancel()
                session.saveTask?.cancel()
                session.undoManager.removeAllActions()
            }
            sessions.removeValue(forKey: id)
            logEvent(.noteDeleted, noteID: id, fields: ["operation": location == .nas ? "nas" : "local"])
            return location
        } catch {
            logEvent(.noteDeleteFailed, noteID: id, error: error)
            switch error {
            case SyncError.trashUncertain, NoteStationError.api(code: 1033), NoteStationError.permissionDenied,
                 NoteStationError.notConnected, NoteStationError.sessionExpired, NoteStationError.transport, NoteStationError.http:
                throw TrashDeletionError.nasUnverified
            default:
                throw error
            }
        }
    }

    func promptPermanentlyDelete(_ session: EditorSession) {
        guard sessions[session.id] === session, session.workspaceGeneration == accountGeneration else { return }
        promptPermanentlyDelete(noteID: session.id, title: session.note.title)
    }

    func promptPermanentlyDelete(noteID: UUID, title: String) {
        guard canStartTrashDeletion else { return }
        let account = accountGeneration
        let confirmedRemoteID = summaries.first { $0.id == noteID }?.remoteID
        let message = confirmedRemoteID != nil
            ? appText("A verified note in the NAS Trash will be deleted there and on other devices. If the NAS reports the note is missing, or the note is unavailable and absent from the NAS list, only the copy on this Mac will be deleted.")
            : appText("This permanently deletes the local note and its history and cancels pending sync.")
        guard confirmDeletion(title: appText("Permanently delete “%@”?", title),
                              message: trashConfirmationMessage(message, includesNAS: confirmedRemoteID != nil),
                              button: appText("Delete Permanently")) else { return }
        Task {
            guard account == accountGeneration else { return }
            do {
                try await permanentlyDelete(noteID: noteID, confirmedRemoteID: confirmedRemoteID)
            } catch { if account == accountGeneration { errorMessage = error.localizedDescription } }
        }
    }

    func promptDeleteHeldLocalDraft(_ session: EditorSession) {
        guard canStartTrashDeletion, canDeleteHeldLocalDraft(session) else { return }
        let account = accountGeneration
        guard confirmDeletion(title: appText("Cancel Sync and Delete from This Mac?"),
                              message: appText("This permanently deletes the local note and its history and cancels pending sync."),
                              button: appText("Delete from This Mac")) else { return }
        Task {
            guard account == accountGeneration else { return }
            do { try await deleteHeldLocalDraft(noteID: session.id) }
            catch { if account == accountGeneration { errorMessage = error.localizedDescription } }
        }
    }

    func promptEmptyTrash() {
        guard canStartTrashDeletion else { return }
        let account = accountGeneration
        let trash = summaries.filter(\.isTrashed)
        let ids = trash.map(\.id)
        let confirmedRemoteIDs = Dictionary(uniqueKeysWithValues: trash.compactMap { note in
            note.remoteID.map { (note.id, $0) }
        })
        let message = appText("Attempt to permanently delete %@ notes. If the NAS reports a note is missing, or the note is unavailable and absent from the NAS list, only the copy on this Mac will be deleted.", AppLocalization.number(ids.count))
        guard !ids.isEmpty,
              confirmDeletion(title: appText("Empty Trash?"),
                              message: trashConfirmationMessage(message, includesNAS: !confirmedRemoteIDs.isEmpty),
                              button: appText("Empty Trash")) else { return }
        Task {
            guard account == accountGeneration else { return }
            do {
                let result = try await emptyTrash(noteIDs: ids, confirmedRemoteIDs: confirmedRemoteIDs)
                guard account == accountGeneration else { return }
                let alert = NSAlert()
                alert.messageText = appText("Empty Trash Results")
                alert.informativeText = appText("Deleted on NAS %@ · Deleted only on this Mac %@ · Remaining %@",
                                                AppLocalization.number(result.deletedOnNAS), AppLocalization.number(result.deletedLocally),
                                                AppLocalization.number(result.remaining))
                alert.runModal()
            } catch { if account == accountGeneration { errorMessage = error.localizedDescription } }
        }
    }

    private func trashConfirmationMessage(_ message: String, includesNAS: Bool) -> String {
        guard includesNAS else { return message }
        return message + "\n\n" + appText("A note restored on another device during deletion may still be permanently deleted by the NAS.")
    }

    private func confirmDeletion(title: String, message: String, button: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message + "\n\n" + appText("Permanently deleted items cannot be restored.")
        alert.alertStyle = .critical
        alert.addButton(withTitle: button).keyEquivalent = ""
        alert.addButton(withTitle: appText("Cancel")).keyEquivalent = "\r"
        return alert.runModal() == .alertFirstButtonReturn
    }
}
