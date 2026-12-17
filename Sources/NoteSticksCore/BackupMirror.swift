import Foundation

/// Keeps a second copy of the backups in another folder: another disk, or a
/// share on a server. With the notes and their backups on one disk, losing
/// that disk loses both.
///
/// It only ever copies finished backup files. The live database is never
/// opened from there: SQLite over a network share is how databases get corrupted.
public enum BackupMirror {
    public struct Report: Equatable {
        public var copied = 0
        public var removed = 0

        public init(copied: Int = 0, removed: Int = 0) {
            self.copied = copied
            self.removed = removed
        }
    }

    public enum Failure: Error, Equatable, LocalizedError {
        /// The folder is not there right now: the disk is unplugged or the share is not mounted.
        case folderUnavailable(String)
        case copyDiffers(String)

        public var errorDescription: String? {
            switch self {
            case .folderUnavailable(let path):
                return "The folder \(path) is not available."
            case .copyDiffers(let path):
                return "The copy at \(path) does not match the original."
            }
        }
    }

    /// Where the volume holding `folder` is mounted right now, such as
    /// "/Volumes/Server".
    public static func volume(of folder: URL) -> String? {
        (try? folder.resourceValues(forKeys: [.volumeURLKey]))?.volume?.path
    }

    /// Copies every backup the folder does not have yet, then trims the folder
    /// to the newest `keep`.
    ///
    /// - Parameter expectedVolume: the volume the folder was on when it was
    ///   chosen. A share that is not mounted can leave an empty local folder
    ///   at the same path; writing there would look like a backup and protect
    ///   nothing. `nil` skips the check.
    /// - Throws: `Failure.folderUnavailable` when the folder is missing. It is
    ///   never created here, for the same reason.
    @discardableResult
    public static func sync(backups: [URL], to folder: URL, expectedVolume: String?, keep: Int) throws -> Report {
        let files = FileManager.default
        var isDirectory: ObjCBool = false
        guard files.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue,
              expectedVolume == nil || volume(of: folder) == expectedVolume
        else { throw Failure.folderUnavailable(folder.path) }

        var report = Report()
        for source in backups {
            let destination = folder.appendingPathComponent(source.lastPathComponent)
            // Backups are never rewritten, so same name and same size is the same file.
            if let size = size(of: destination), size == self.size(of: source) { continue }
            let partial = folder.appendingPathComponent("\(source.lastPathComponent).partial")
            try? files.removeItem(at: partial)
            // The bytes only. FileManager.copyItem also copies permissions and
            // extended attributes, and an SMB share refuses those: the copy
            // fails with "you don't have permission".
            try Data(contentsOf: source).write(to: partial)
            // Read it back: a copy cut short by the network must not count as a backup.
            guard files.contentsEqual(atPath: source.path, andPath: partial.path) else {
                try? files.removeItem(at: partial)
                throw Failure.copyDiffers(destination.path)
            }
            if files.fileExists(atPath: destination.path) { try files.removeItem(at: destination) }
            try files.moveItem(at: partial, to: destination)
            report.copied += 1
        }

        // Only files this app wrote are ever removed from the folder.
        let mirrored = ((try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter(NoteStore.isRotatingBackup)
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
        for old in mirrored.dropFirst(keep) {
            if (try? files.removeItem(at: old)) != nil { report.removed += 1 }
        }
        return report
    }

    private static func size(of url: URL) -> Int? {
        (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
    }
}
