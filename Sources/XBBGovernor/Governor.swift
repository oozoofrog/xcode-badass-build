import Foundation

public struct BudgetRequest: Sendable {
    public let environment: [String: String]
    public let otherLeaseJobs: [Int]

    public init(environment: [String: String] = ProcessInfo.processInfo.environment, otherLeaseJobs: [Int] = []) {
        self.environment = environment
        self.otherLeaseJobs = otherLeaseJobs
    }
}

public struct JobBudget: Sendable, Equatable {
    public let cap: Int
    public let jobs: Int
    public let inject: Bool

    public init(cap: Int, jobs: Int, inject: Bool) {
        self.cap = cap
        self.jobs = jobs
        self.inject = inject
    }
}

public enum Governor {
    public static func budget(_ request: BudgetRequest) -> JobBudget {
        let cap = ProcessInfo.processInfo.activeProcessorCount
        return JobBudget(cap: cap, jobs: cap, inject: false)
    }
}
