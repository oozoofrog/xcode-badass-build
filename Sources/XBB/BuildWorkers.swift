import Foundation

/// Blocking tool processes run outside Swift's cooperative pool. All targets
/// share one queue, and each submits at most one window of its inputs at a time.
/// The window follows the live job limit while a build runs.
struct BuildWorkers: Sendable {
    final class Pool: Sendable {
        let queue = OperationQueue()
        let planJobs: Int

        init(planJobs: Int) {
            self.planJobs = planJobs
            queue.maxConcurrentOperationCount = planJobs
        }
    }

    private let pool: Pool

    /// `jobs` is a live width, normally `Options.liveJobs(for:)`.
    init(_ jobs: Int) {
        let limit = LiveJobLimit.shared
        self.init(planJobs: limit.claimPlan(for: jobs) ?? jobs, limit: limit)
    }

    /// At most `planJobs` wide, and narrower while `limit` is lower.
    init(planJobs: Int, limit: LiveJobLimit) {
        pool = Pool(planJobs: planJobs)
        limit.attach(pool)
    }

    var width: Int { pool.queue.maxConcurrentOperationCount }

    // Retain input order for the linker, libtool and generated source lists.
    func map<Input: Sendable, Output: Sendable>(
        _ sources: [Input], _ operation: @escaping @Sendable (Input) throws -> Output
    ) async throws -> [Output] {
        let queue = pool.queue
        // OperationQueue does not inherit the task's file hash cache.
        let cache = NativeCache.current
        return try await withThrowingTaskGroup(of: (Int, Output).self) { group in
            var outputs = [Output?](repeating: nil, count: sources.count)
            var next = 0
            var submitted = 0
            // Read the width at each submission: a change applies to the next input,
            // and the queue itself holds back inputs that were already submitted.
            func fill() {
                while next < sources.count, submitted < max(1, width) {
                    let index = next
                    group.addTask {
                        try Task.checkCancellation()
                        let output: Output = try await withCheckedThrowingContinuation { continuation in
                            queue.addOperation {
                                let result = Result {
                                    try NativeCache.$current.withValue(cache) { try operation(sources[index]) }
                                }
                                continuation.resume(with: result)
                            }
                        }
                        return (index, output)
                    }
                    next += 1
                    submitted += 1
                }
            }
            fill()
            while let (index, output) = try await group.next() {
                outputs[index] = output
                submitted -= 1
                fill()
            }
            return outputs.compactMap { $0 }
        }
    }
}
