import Darwin
import Foundation

enum Clone {
    /// The destination must not exist. Non-APFS and cross-volume builds can still reuse data.
    @discardableResult
    static func file(_ source: URL, to destination: URL) throws -> Bool {
        if clonefile(source.path, destination.path, UInt32(CLONE_NOFOLLOW)) == 0 { return true }
        guard errno == EXDEV || errno == ENOTSUP else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        try FileManager.default.copyItem(at: source, to: destination)
        return false
    }
}
