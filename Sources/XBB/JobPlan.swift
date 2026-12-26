import Foundation

extension Options {
    static var defaultJobs: Int { ProcessInfo.processInfo.activeProcessorCount }
    static func liveJobs(for jobs: Int) -> Int { jobs }
    var planJobs: Int { jobs }
    var liveJobs: Int { Self.liveJobs(for: jobs) }
    func driverJobs(activeSwiftTargets: Int) -> Int { jobs }
}
