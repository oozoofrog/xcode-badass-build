import Foundation

/// Extract just the main Swift driver, two links and two App Intents jobs.
/// The input is trusted like a project file. Never execute a log line as a shell script.
struct PreparedRecipe {
    let swift: [String]
    let links: [[String]]
    let metadata: [String]
    let training: [String]
    let objects: URL
    let reference: URL

    static func value(_ flag: String, in args: [String]) throws -> String {
        guard let i = args.firstIndex(of: flag), i == args.lastIndex(of: flag), args.indices.contains(i + 1)
        else { throw BuildError("Expected one \(flag) in the prepared command") }
        return args[i + 1]
    }

    init(log: String, checkout: URL, bin: URL, sdk: String) throws {
        let lines = log.utf8.split(separator: 10, omittingEmptySubsequences: false)
        let suffix = "(in target 'podcasts' from project 'podcasts')"
        var jobs = [String: [[String]]]()
        for i in lines.indices
        where lines[i].suffix(suffix.utf8.count).elementsEqual(suffix.utf8) && i + 2 < lines.count {
            let title = String(decoding: lines[i].dropLast(suffix.utf8.count), as: UTF8.self)
            let key: String
            if title.hasPrefix("SwiftDriver podcasts normal arm64 ") {
                key = "swiftc"
            } else if title.hasPrefix("Ld "), title.contains("/podcasts.app/podcasts.debug.dylib normal ") {
                key = "dylib"
            } else if title.hasPrefix("Ld "), title.contains("/podcasts.app/podcasts normal ") {
                key = "main"
            } else if title == "ExtractAppIntentsMetadata " {
                key = "appintentsmetadataprocessor"
            } else if title == "AppIntentsSSUTraining " {
                key = "appintentsnltrainingprocessor"
            } else {
                continue
            }
            guard try words(String(decoding: lines[i + 1], as: UTF8.self)) == ["cd", checkout.path] else {
                throw BuildError("Prepared job does not belong to this checkout")
            }
            var command = try words(String(decoding: lines[i + 2], as: UTF8.self))
            if key == "swiftc", command.starts(with: ["builtin-SwiftDriver", "--"]) { command.removeFirst(2) }
            let tool = key == "dylib" || key == "main" ? "clang" : key
            guard command.first == bin.appendingPathComponent(tool).path else {
                throw BuildError("Prepared job requires the active toolchain's \(tool)")
            }
            jobs[key, default: []].append(Array(command.dropFirst()))
        }
        func job(_ key: String) throws -> [String] {
            guard let candidates = jobs[key], candidates.count == 1 else {
                throw BuildError("Expected one \(key) job for podcasts in a full Xcode log")
            }
            return candidates[0]
        }
        guard log.contains("** BUILD SUCCEEDED **") else { throw BuildError("Incomplete Xcode build log") }
        let driver = try job("swiftc")
        let target = try Self.value("-target", in: driver)
        let map = try Self.value("-output-file-map", in: driver)
        let build = URL(fileURLWithPath: map).deletingLastPathComponent()
        let bundle = URL(fileURLWithPath: try Self.value("-o", in: job("main"))).deletingLastPathComponent()
        let expected =
            "/Build/Intermediates.noindex/podcasts.build/Debug-iphonesimulator/podcasts.build/Objects-normal/arm64"
        let derived = String(build.path.dropLast(expected.count))
        guard build.path.hasSuffix(expected), map == build.path + "/podcasts-OutputFileMap.json",
            bundle.path == derived + "/Build/Products/Debug-iphonesimulator/podcasts.app",
            driver.contains("@" + build.path + "/podcasts.SwiftFileList"), driver.contains("-incremental"),
            target.hasPrefix("arm64-apple-ios"), target.hasSuffix("-simulator"),
            try Self.value("-sdk", in: driver) == sdk, try Self.value("-module-name", in: driver) == "podcasts",
            try Self.value("-working-directory", in: driver) == checkout.path
        else { throw BuildError("Expected an arm64 Debug simulator build with matching SDK and checkout") }
        for (name, file) in [("dylib", "podcasts.debug.dylib"), ("main", "podcasts")] {
            let flags = try job(name)
            guard try Self.value("-o", in: flags) == bundle.path + "/" + file,
                try Self.value("-isysroot", in: flags) == sdk, try Self.value("-target", in: flags) == target
            else { throw BuildError("Mismatched prepared link job") }
        }
        guard try Self.value("-filelist", in: job("dylib")) == build.path + "/podcasts.LinkFileList",
            try Self.value("--output", in: job("appintentsmetadataprocessor")) == bundle.path,
            try Self.value("--product-path", in: job("appintentsnltrainingprocessor")) == bundle.path
        else { throw BuildError("Mismatched prepared app jobs") }
        objects = build
        reference = bundle
        swift = driver
        links = try [job("dylib"), job("main")]
        metadata = try job("appintentsmetadataprocessor")
        training = try job("appintentsnltrainingprocessor")
    }

    func compileArguments(work: URL, cache: URL) throws -> [String] {
        var result = [String]()
        var it = swift.makeIterator()
        while let arg = it.next() {
            switch arg {
            case "-explicit-module-build", "-save-temps", "-experimental-emit-module-separately": continue
            case "-index-store-path", "-index-unit-output-path", "-emit-localized-strings-path",
                "-emit-module-interface-path", "-emit-private-module-interface-path", "-emit-module-source-info-path",
                "-emit-module-doc-path", "-emit-abi-descriptor-path", "-serialize-diagnostics-path", "-o":
                throw BuildError("Unsupported output option in prepared driver: \(arg)")
            case "-module-cache-path", "-sdk-module-cache-path", "-clang-scanner-module-cache-path",
                "-dependency-scan-serialize-diagnostics-path":
                _ = it.next()
            case "-output-file-map", "-emit-module-path", "-emit-objc-header-path":
                guard let path = it.next(), path == objects.path + "/" + URL(fileURLWithPath: path).lastPathComponent
                else { throw BuildError("Unexpected Swift output at \(arg)") }
                result += [arg, work.appendingPathComponent(URL(fileURLWithPath: path).lastPathComponent).path]
            default: result.append(arg)
            }
        }
        return result + [
            "-module-cache-path", cache.path, "-enable-incremental-file-hashing", "-no-emit-module-separately",
        ]
    }
}
