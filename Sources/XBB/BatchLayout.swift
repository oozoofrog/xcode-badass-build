/// Predict swift-driver's primary-file groups without reordering the source
/// list. The driver still decides which inputs need recompilation on edits.
enum BatchLayout {
    static func groups(files: Int, count: Int, seed: Int?) -> [Int] {
        var groups = [Int]()
        groups.reserveCapacity(files)
        for i in 0..<count {
            let size = files / count + (i < files % count ? 1 : 0)
            groups.append(contentsOf: repeatElement(i, count: size))
        }
        if let seed {
            var rng = Generator(seed)
            groups.shuffle(using: &rng)
        }
        return groups
    }

    /// Source bytes are a cold-build proxy for frontend work. Bound planning
    /// cost and keep the driver's natural order for already balanced batches.
    static func seed(sizes: [Int], count: Int) -> Int? {
        guard (2...128).contains(count), sizes.count > count else { return nil }
        func peak(_ seed: Int?) -> Int {
            let groups = groups(files: sizes.count, count: count, seed: seed)
            var loads = [Int](repeating: 0, count: count)
            for i in sizes.indices { loads[groups[i]] += sizes[i] }
            return loads.max() ?? 0
        }
        let original = peak(nil)
        let minimum = sizes.reduce(0, +) / count
        guard original > minimum + minimum / 20 else { return nil }
        var best = original
        var choice: Int?
        for seed in 1...min(128, max(1, 1_000_000 / sizes.count)) {
            let candidate = peak(seed)
            if candidate < best {
                best = candidate
                choice = seed
                if best == minimum { break }
            }
        }
        return best < original - original / 20 ? choice : nil
    }

    // SplitMix64 seeds xoshiro256** as in swift-driver's
    // PredictableRandomNumberGenerator. DriverTests compares actual jobs.
    private struct Generator: RandomNumberGenerator {
        var a, b, c, d: UInt64
        init(_ seed: Int) {
            var state = UInt64(seed)
            func word() -> UInt64 {
                state &+= 0x9E37_79B9_7F4A_7C15
                let x = (state ^ (state >> 30)) &* 0xBF58_476D_1CE4_E5B9
                let y = (x ^ (x >> 27)) &* 0x94D0_49BB_1331_11EB
                return y ^ (y >> 31)
            }
            (a, b, c, d) = (word(), word(), word(), word())
        }
        mutating func next() -> UInt64 {
            let x = b &* 5
            let y = b ^ d
            let z = a ^ c
            (a, b, c, d) = (a ^ y, b ^ z, z ^ (b << 17), (y << 45) | (y >> 19))
            return ((x << 7) | (x >> 57)) &* 9
        }
    }
}
