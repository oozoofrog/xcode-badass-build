import Foundation

/// Blocking tool processes run outside Swift's cooperative pool. All targets
/// share one queue, and each submits at most one window of its inputs at a time.
struct BuildWorkers: Sendable {
    private let queue = OperationQueue()

    init(_ jobs: Int) {
        queue.maxConcurrentOperationCount = jobs
    }

    // Retain input order for the linker, libtool and generated source lists.
    func map<Input: Sendable, Output: Sendable>(
        _ sources: [Input], _ operation: @escaping @Sendable (Input) throws -> Output
    ) async throws -> [Output] {
        try await withThrowingTaskGroup(of: (Int, Output).self) { group in
            var outputs = [Output?](repeating: nil, count: sources.count)
            var next = 0
            func submit(_ index: Int) {
                group.addTask {
                    try Task.checkCancellation()
                    let output: Output = try await withCheckedThrowingContinuation { continuation in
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
            return outputs.compactMap { $0 }
        }
    }
}
