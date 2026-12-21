import Foundation

/// Blocking tool processes run outside Swift's cooperative pool. All targets
/// share one queue, and each submits at most one window of its inputs at a time.
struct BuildWorkers: Sendable {
    private let queue = OperationQueue()

    init(_ jobs: Int) {
        queue.maxConcurrentOperationCount = jobs
    }

    // Retain input order for the linker, libtool and generated source lists.
    func map(_ sources: [URL], _ operation: @escaping @Sendable (URL) throws -> URL) async throws -> [URL] {
        return try await withThrowingTaskGroup(of: (Int, URL).self) { group in
            var outputs = sources
            var next = 0
            func submit(_ index: Int) {
                group.addTask {
                    try Task.checkCancellation()
                    let output: URL = try await withCheckedThrowingContinuation { continuation in
                        queue.addOperation {
                            continuation.resume(with: Result { try operation(sources[index]) })
                        }
                    }
                    return (index, output)
                }
            }
            while next < min(queue.maxConcurrentOperationCount, sources.count) {
                submit(next)
                next += 1
            }
            while let (index, output) = try await group.next() {
                outputs[index] = output
                if next < sources.count {
                    submit(next)
                    next += 1
                }
            }
            return outputs
        }
    }
}
