import Foundation

/// Swift's source index is separate from its serialized declarations. Only
/// transplant compiler-produced locations when both sets of records and all
/// referenced tables still agree. Any other layout requires a fresh emission.
/// See swift/lib/Serialization/{SourceInfoFormat.h,SerializeDoc.cpp}.
struct SwiftSourceInfo {
    private var data: Data
    private let control: Range<Int>
    private let files: Range<Int>
    private let locations: Range<Int>
    private static let fileSize = 84  // path, two interface hashes, mtime and size
    private static let locationSize = 92  // path, doc ranges, three source locations

    private static func word(_ data: Data, _ offset: Int) -> Int {
        Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }.littleEndian)
    }

    init?(_ data: Data, sources: [URL]) {
        // LLVM bitstream. Skip BLOCKINFO and CONTROL by their word counts.
        guard data.startIndex == 0, data.count >= 12, !sources.isEmpty,
            Self.word(data, 0) == 0x8E8F_9FF0, Self.word(data, 4) == 0x801
        else { return nil }
        let outer = 12 + 4 * Self.word(data, 8)
        guard outer + 16 <= data.count, Self.word(data, outer) == 0x80701,
            outer + 8 + 4 * Self.word(data, outer + 4) == data.count,
            Self.word(data, outer + 8) == 0xC25
        else { return nil }
        let block = outer + 16 + 4 * Self.word(data, outer + 12)
        guard block + 8 <= data.count, block >= outer + 32, Self.word(data, block) == 0x100705,
            block + 12 + 4 * Self.word(data, block + 4) == data.count
        else { return nil }
        // Each of the first two blob records has a 26-bit definition and
        // abbreviation ID, a VBR6 byte count, and 32-bit alignment.
        func blob(at offset: Int, prefix: Int) -> Range<Int>? {
            guard offset + 8 <= data.count else { return nil }
            let header = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self) }.littleEndian
            guard header & 0x3ff_ffff == prefix else { return nil }
            var value = Int(header >> 26)
            var length = 0
            for shift in stride(from: 0, through: 25, by: 5) {
                length |= (value & 31) << shift
                if value & 32 == 0 {
                    let start = offset + (shift == 0 ? 4 : 8)
                    guard value < 32, start + length <= data.count else { return nil }
                    return start..<(start + length)
                }
                value >>= 6
            }
            return nil
        }
        guard let files = blob(at: block + 8, prefix: 0x1281622),
            files.count == sources.count * Self.fileSize,
            let locations = blob(at: files.upperBound, prefix: 0x1680622),
            locations.count.isMultiple(of: Self.locationSize)
        else { return nil }
        var paths = Data()
        for (i, file) in sources.enumerated() {
            guard Self.word(data, files.lowerBound + i * Self.fileSize) == paths.count else { return nil }
            paths.append(contentsOf: file.path.utf8)
            paths.append(0)
        }
        guard data.range(of: paths, in: locations.upperBound..<data.count) != nil else { return nil }
        self.data = data
        self.control = (outer + 8)..<block
        self.files = files
        self.locations = locations
    }

    /// A file's own source index must retain its declaration order, USRs,
    /// paths, documentation ranges and both interface hashes. The full index
    /// uses different offsets into its string and documentation tables.
    private mutating func update(_ index: Int, from old: Self, to new: Self) -> Bool {
        let file = files.lowerBound + index * Self.fileSize
        let single = old.files.lowerBound
        guard control == old.control, data[control] == old.data[control],
            old.files == new.files, old.locations == new.locations,
            old.data[..<(single + 68)] == new.data[..<(single + 68)],
            old.data[old.locations.upperBound...] == new.data[new.locations.upperBound...],
            data[(file + 4)..<(file + 84)] == old.data[(single + 4)..<(single + 84)]
        else { return false }
        let path = Self.word(data, file)
        data[(file + 68)..<(file + 84)] = new.data[(single + 68)..<(single + 84)]
        var part = old.locations.lowerBound
        for full in stride(from: locations.lowerBound, to: locations.upperBound, by: Self.locationSize)
        where Self.word(data, full) == path {
            guard part < old.locations.upperBound, Self.word(old.data, part) == 0,
                old.data[part..<(part + 8)] == new.data[part..<(part + 8)]
            else { return false }
            for start in [8, 36, 64] {
                let p = part + start
                let f = full + start
                guard Self.word(old.data, p + 24) == Self.word(new.data, p + 24),
                    old.data[p..<(p + 24)] == data[f..<(f + 24)]
                else { return false }
                data[f..<(f + 24)] = new.data[p..<(p + 24)]
            }
            part += Self.locationSize
        }
        return part == old.locations.upperBound
    }

    static func refreshing(_ original: Data, sources: [URL], before: [Data], after: [Data]) -> Data? {
        guard sources.count == before.count, sources.count == after.count,
            var result = Self(original, sources: sources)
        else { return nil }
        for i in sources.indices where before[i] != after[i] {
            guard let old = Self(before[i], sources: [sources[i]]), let new = Self(after[i], sources: [sources[i]]),
                result.update(i, from: old, to: new)
            else { return nil }
        }
        return result.data
    }
}
