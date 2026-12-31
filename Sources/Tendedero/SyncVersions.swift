import Foundation

/// A recovered version stays local and is deliberately excluded from the upload payload.
struct PictureMetadata: Codable, Equatable {
    let name, note, tags, ocr:String

    init(_ record:CaptureRecord) {
        name = record.name; note = record.note; tags = record.tags; ocr = record.ocrText ?? ""
    }
    init(_ picture:RemoteLibrary.Picture) {
        name = picture.name; note = picture.note; tags = picture.tags; ocr = picture.ocr
    }
    func apply(to record:inout CaptureRecord) {
        record.name = name; record.note = note; record.tags = tags; record.ocrText = ocr
    }
}

extension WebsiteCapture {
    func updateRecord(_ id:String, change:(inout CaptureRecord)->Void) throws {
        guard let i = records.firstIndex(where: { $0.id == id }) else { throw CocoaError(.fileNoSuchFile) }
        let before = records[i]
        var next = before
        change(&next)
        guard next != before else { return }
        records[i] = next
        do { try persist() } catch { records[i] = before; throw error }
    }

    /// A stale comparison window must not accept a newer, unseen version.
    @discardableResult
    func resolve(_ local:CaptureRecord, useCloud:Bool) -> Bool {
        guard let remote = local.remoteConflict, remote.digest == local.id,
              local.originalAvailable, (try? PictureTransfer.date(remote.modifiedAt)) != nil,
              records.first(where: { $0.id == local.id }) == local else {
            message = "版本已变化，请重新核对"
            return false
        }
        do {
            try updateRecord(local.id) { row in
                row.previousMetadata = useCloud ? PictureMetadata(local) : PictureMetadata(remote)
                if useCloud { PictureMetadata(remote).apply(to:&row) }
                row.remoteStamp = remote.modifiedAt
                row.vaultSyncedAt = useCloud ? Date() : nil
                row.vaultError = nil
                row.remoteConflict = nil
            }
            message = useCloud ? "已采用云端内容，上一个版本保留在本机" : "已保留本机内容，等待同步"
            return true
        } catch { message = error.localizedDescription; return false }
    }

    func restorePrevious(_ record:CaptureRecord) {
        guard let previous = record.previousMetadata, record.remoteConflict == nil,
              records.first(where: { $0.id == record.id }) == record else { return }
        do {
            try updateRecord(record.id) { row in
                row.previousMetadata = PictureMetadata(record)
                previous.apply(to:&row)
                row.vaultSyncedAt = nil; row.vaultError = nil
            }
            message = "已恢复上一版，等待同步"
        } catch { message = error.localizedDescription }
    }
}

extension RemoteLibrary.Memo {
    func equivalent(to note:TextNote) -> Bool {
        id == note.id && title == note.title && markdown == note.markdown &&
        tags == note.tags && sourceURL == note.sourceURL && attachments == note.attachments
    }

    @MainActor func decodedNote(deletedAt:Date?) throws -> TextNote {
        guard UUID(uuidString:id) != nil, version > 0, attachments.allSatisfy(Merge.valid) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return try TextNote(id:id,title:title,deletedAt:deletedAt,markdown:markdown,tags:tags,
                            sourceURL:sourceURL,collectedAt:PictureTransfer.date(collectedAt),
                            modifiedAt:PictureTransfer.date(modifiedAt),attachments:attachments,
                            version:version,syncedAt:Date())
    }
}

extension Notes {
    func receive(_ cloud:RemoteLibrary) throws -> Int {
        guard !busy, syncReadable else { return 0 }
        var rows = records
        var conflicts = 0
        for remote in cloud.notes {
            guard UUID(uuidString:remote.id) != nil, remote.version > 0, remote.attachments.allSatisfy(Merge.valid) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let i = rows.firstIndex { $0.id == remote.id }
            let old = i.map { rows[$0] }
            if let i, let old {
                if old.version >= remote.version || (old.remoteConflict?.version ?? 0) > remote.version { continue }
                if old.syncedAt == nil {
                    if remote.equivalent(to:old) {
                        rows[i].version = remote.version; rows[i].syncedAt = Date()
                        rows[i].wantsSync = false; rows[i].error = nil; rows[i].remoteConflict = nil
                    } else {
                        rows[i].remoteConflict = remote
                        rows[i].wantsSync = false
                        conflicts += 1
                    }
                    continue
                }
            }
            // For existing rows deletion/restoration has a separate revision stream.
            let trashed = old == nil && cloud.rows["trash:"+remote.id]?.value == "1"
            let note = try remote.decodedNote(deletedAt:trashed ? Date() : old?.deletedAt)
            if let i { rows[i] = note } else { rows.append(note) }
        }
        if rows != records {
            let prior = records
            records = rows.sorted { $0.collectedAt > $1.collectedAt }
            guard persist() else { records = prior; throw CocoaError(.fileWriteUnknown) }
        }
        return conflicts
    }

    /// Keep both documents. Preserve the shared ID and version for the server's
    /// copy. The local draft gets a new ID, including its attachment references.
    @discardableResult func separateVersions(_ local:TextNote) -> Bool {
        guard let remote = local.remoteConflict, remote.id == local.id, remote.version > local.version,
              !busy, let i = records.firstIndex(of:local), let cloud = try? remote.decodedNote(deletedAt:local.deletedAt) else {
            message = "版本已变化，请重新核对"
            return false
        }
        var copy = local
        copy.id = UUID().uuidString.lowercased()
        copy.title = String((local.title.isEmpty ? "未命名笔记" : local.title).prefix(490)) + "（本机副本）"
        copy.automaticTitle = false
        copy.collectedAt = Date(); copy.modifiedAt = Date(); copy.deletedAt = nil
        copy.remoteConflict = nil; copy.wantsSync = false; copy.syncedAt = nil; copy.error = nil; copy.version = 0
        let previous = records
        records[i] = cloud
        records.insert(copy,at:0)
        guard persist() else { records = previous; return false }
        search = ""; showingTrash = false; selected = copy.id
        message = "已保留两份笔记，本机副本按同步设置处理"
        return true
    }
}
