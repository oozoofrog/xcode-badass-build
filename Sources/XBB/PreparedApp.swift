import Foundation

/// An opt-in, local edit loop. The original DerivedData tree stays read-only.
func rebuildPodcasts(_ options: Options, log: URL) async throws -> URL {
    let checkout = options.project.deletingLastPathComponent().resolvingSymlinksInPath()
    guard options.project.lastPathComponent == "podcasts.xcodeproj",
        FileManager.default.fileExists(atPath: options.project.appendingPathComponent("project.pbxproj").path)
    else { throw BuildError("Expected Pocket Casts podcasts.xcodeproj") }
    let runner = Runner(directory: checkout, verbose: options.verbose)
    let swift = try runner.execute("/usr/bin/xcrun", ["--find", "swiftc"], capture: true)
    let bin = URL(fileURLWithPath: swift).deletingLastPathComponent()
    let tools = try Toolchain(.iphonesimulator, bin: bin, runner: runner)
    let bytes = try Data(contentsOf: log)
    let recipe = try PreparedRecipe(
        log: String(decoding: bytes, as: UTF8.self), checkout: checkout, bin: bin, sdk: tools.root)
    let derived = (0..<4).reduce(recipe.reference) { url, _ in url.deletingLastPathComponent() }
    let directory = options.output.resolvingSymlinksInPath()
    for root in [checkout, derived] where (directory.path + "/").hasPrefix(root.resolvingSymlinksInPath().path + "/") {
        throw BuildError("Choose a --build-dir outside the checkout and Xcode DerivedData")
    }
    return try await withWorkspace(directory) { state in
        let product = directory.appendingPathComponent("podcasts.app")
        let work = state.appendingPathComponent("prepared-objects")
        let receipt = state.appendingPathComponent("prepared.json")
        let baseline = state.appendingPathComponent("reference")
        let cache = state.appendingPathComponent("ModuleCache")
        let files = try PreparedInputs(recipe: recipe, work: work, runner: runner)
        let fresh = !FileManager.default.fileExists(atPath: baseline.path)
        try files.checkCheckout(runner, initial: fresh)
        let recipeKey = try fingerprint([log])
        let products = recipe.reference.deletingLastPathComponent().deletingLastPathComponent()
        func fixedKey() throws -> String {
            try digest([fingerprint(files.fixed), preparedTreeStamp(products)])
        }
        let frozenKey = try fixedKey()
        let key = try digest([tools.identity, recipeKey, frozenKey])
        if fresh {
            try runner.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", recipe.reference.path])
            try Data(key.utf8).write(to: baseline, options: .atomic)
        } else if try Data(contentsOf: baseline) != Data(key.utf8) {
            throw BuildError("Prepared inputs changed. Prepare again with a new build directory")
        }
        let sourceKeys = try files.sources.map { try fingerprint([$0]) }
        let previous = Record.read(receipt)
        let warm =
            previous?.input == key && previous?.sourceKeys.count == sourceKeys.count
            && (try? preparedTreeStamp(work)) == previous?.output
        if warm, previous?.sourceKeys == sourceKeys, let last = previous?.linkKey,
            (try? preparedTreeStamp(product)) == last
        {
            print("[cached] podcasts")
            return product
        }
        try runner.run("/usr/bin/make", ["lint_changed"])
        if FileManager.default.fileExists(atPath: receipt.path) { try FileManager.default.removeItem(at: receipt) }
        if warm, let previous {
            for i in sourceKeys.indices where previous.sourceKeys[i] != sourceKeys[i] {
                // Swift's timestamp checks alone can miss same-size edits with preserved mtimes.
                try FileManager.default.removeItem(at: files.outputs[i])
            }
        } else {
            try resetDirectory(work)
            try resetDirectory(cache)
            try files.write(to: work)
        }
        print("[swiftc] podcasts (\(files.sources.count) sources, \(warm ? "incremental" : "fresh Swift"))")
        try runner.run(swift, recipe.compileArguments(work: work, cache: cache))
        guard files.outputs.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) else {
            throw BuildError("Swift did not produce every object")
        }
        let stage = state.appendingPathComponent("prepared-stage")
        try resetDirectory(stage)
        defer { try? FileManager.default.removeItem(at: stage) }
        let bundle = stage.appendingPathComponent(product.lastPathComponent)
        try recipe.assemble(bundle, work: work, runner: runner, bin: bin)
        try files.checkCheckout(runner, initial: false)
        guard try files.sources.map({ try fingerprint([$0]) }) == sourceKeys,
            try fixedKey() == frozenKey, try fingerprint([log]) == recipeKey
        else {
            throw BuildError("Inputs changed while rebuilding")
        }
        let record = try Record(
            input: key, output: preparedTreeStamp(work), sourceKeys: sourceKeys,
            linkKey: preparedTreeStamp(bundle))
        try publish(bundle, as: product, owner: state.appendingPathComponent("prepared.owner"))
        try record.write(to: receipt)
        return product
    }
}

extension PreparedRecipe {
    func assemble(_ bundle: URL, work: URL, runner: Runner, bin: URL) throws {
        let fm = FileManager.default
        try fm.copyItem(at: reference, to: bundle)
        for name in ["podcasts", "podcasts.debug.dylib", "Metadata.appintents"] {
            try fm.removeItem(at: bundle.appendingPathComponent(name))
        }
        for folder in try fm.contentsOfDirectory(at: bundle, includingPropertiesForKeys: nil)
        where folder.pathExtension == "lproj" {
            let nlu = folder.appendingPathComponent("nlu.appintents")
            if fm.fileExists(atPath: nlu.path) { try fm.removeItem(at: nlu) }
        }
        func redirect(_ arg: String) -> String {
            if arg.hasSuffix(".SwiftFileList") { return arg }
            return arg.replacingOccurrences(of: objects.path + "/", with: work.path + "/")
                .replacingOccurrences(of: reference.path, with: bundle.path)
        }
        for flags in links { try runner.run(bin.appendingPathComponent("clang").path, flags.map(redirect)) }
        try runner.run(bin.appendingPathComponent("appintentsmetadataprocessor").path, metadata.map(redirect))
        var args = training.map(redirect)
        _ = try Self.value("--temp-dir-path", in: args)
        if let i = args.firstIndex(of: "--temp-dir-path") { args[i + 1] = work.appendingPathComponent("ssu").path }
        try runner.run(bin.appendingPathComponent("appintentsnltrainingprocessor").path, args)
        let sign = ["-f", "-s", "-", "--timestamp=none", "--generate-entitlement-der"]
        let entitlements = objects.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(
            "podcasts.app.xcent")
        try runner.run("/usr/bin/codesign", sign + [bundle.appendingPathComponent("podcasts.debug.dylib").path])
        try runner.run("/usr/bin/codesign", sign + ["--entitlements", entitlements.path, bundle.path])
        try runner.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", bundle.path])
    }
}
