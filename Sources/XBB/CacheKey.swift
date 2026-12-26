import Foundation

func stateDirectory(for output: URL) -> URL { output.appendingPathComponent(".xbb-state") }

func locationKey(_ url: URL) -> String { url.path }

func defaultOutput(project: URL, configuration: String, sdk: SDK) -> URL {
    project.deletingLastPathComponent().appendingPathComponent(".xbb/\(configuration)-\(sdk.rawValue)")
}
