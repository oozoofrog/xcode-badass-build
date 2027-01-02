import Foundation

struct IntentOutput {
    let input: URL
    let directory: URL
    var swift: URL { directory.appending(path: "swift") }
    var compiled: URL { directory.appending(path: "compiled") }
}

struct BundleBuilder {
    let sdk: String
    let minimumOS: String
    let product: String
    let settings: [String: String]
    let resources: [URL]
    let app: URL
    let work: URL
    let run: (String, [String]) throws -> Void
    var intents: [IntentOutput] = []
    var copies: [ResourceCopy] = []
    var modelVersions: [URL: String] = [:]
    var codegenModels = Set<URL>()
    var toolIdentity = ""
    var shaderWork: URL?

    private struct Platform {
        let supportedPlatform: String
        let devices: [Int]
    }

    private static let platforms: [String: Platform] = [
        "macosx": Platform(supportedPlatform: "MacOSX", devices: []),
        "iphonesimulator": Platform(supportedPlatform: "iPhoneSimulator", devices: [1, 2]),
        "appletvsimulator": Platform(supportedPlatform: "AppleTVSimulator", devices: [3]),
        "watchsimulator": Platform(supportedPlatform: "WatchSimulator", devices: [4]),
        "xrsimulator": Platform(supportedPlatform: "XRSimulator", devices: [7]),
    ]
    private static let deviceNames = [1: "iphone", 2: "ipad", 3: "tv", 4: "watch", 7: "vision"]

    private var isMac: Bool { sdk == "macosx" }
    private var packageType: String {
        switch value("WRAPPER_EXTENSION") ?? app.pathExtension {
        case "appex": "XPC!"
        case "framework": "FMWK"
        case "bundle": "BNDL"
        default: "APPL"
        }
    }
    // Compiler plugins import private, flat frameworks from the workspace search paths.
    private var usesContents: Bool { isMac && packageType != "FMWK" }
    private var contents: URL { usesContents ? app.appendingPathComponent("Contents") : app }
    var resourceRoot: URL { usesContents ? contents.appendingPathComponent("Resources") : contents }
    private var partialPlist: URL { work.appendingPathComponent("AssetCatalogInfo.plist") }
    private var sourceRoot: URL { URL(fileURLWithPath: settings["SRCROOT"] ?? ".", isDirectory: true) }
    var sourcePlist: URL? { projectFile("INFOPLIST_FILE") }
    private var executableName: String { value("EXECUTABLE_NAME") ?? product }

    var infoPlistURL: URL { contents.appendingPathComponent("Info.plist") }
    var executableURL: URL {
        let directory = usesContents ? contents.appendingPathComponent("MacOS") : contents
        return directory.appendingPathComponent(executableName)
    }

    /// An automatic SDK can share one family list across multiple destinations.
    static func selectedFamilies(_ raw: String, sdk: String, supported: [String]) throws -> String {
        guard let platform = platforms[sdk], !platform.devices.isEmpty else { return raw }
        let simulators = [
            "iphoneos": "iphonesimulator", "appletvos": "appletvsimulator",
            "watchos": "watchsimulator", "xros": "xrsimulator",
        ]
        let allowed = Set(
            supported.flatMap { name in
                name == "macosx" ? [6] : platforms[simulators[name] ?? name]?.devices ?? []
            })
        let tokens = raw.split(whereSeparator: { $0.isWhitespace || $0 == "," })
        let all = tokens.compactMap { Int($0) }
        let selected = all.filter(platform.devices.contains)
        guard all.count == tokens.count, all.allSatisfy(allowed.contains), !selected.isEmpty else {
            throw ProjectError.invalid(BundleBuildError.invalidDeviceFamily(raw, sdk).description)
        }
        return selected.map(String.init).joined(separator: ",")
    }

    private func deviceFamilies(_ platform: Platform) throws -> [Int] {
        guard let raw = value("TARGETED_DEVICE_FAMILY"), !isMac else { return platform.devices }
        let tokens = raw.split(whereSeparator: { $0.isWhitespace || $0 == "," })
        let families = tokens.compactMap { Int($0) }
        guard !families.isEmpty, families.count == tokens.count,
            families.allSatisfy(platform.devices.contains)
        else {
            throw BundleBuildError.invalidDeviceFamily(raw, sdk)
        }
        return families
    }

    private func deviceArguments() throws -> [String] {
        guard let platform = Self.platforms[sdk] else { throw BundleBuildError.unsupportedSDK(sdk) }
        let families = try deviceFamilies(platform)
        let devices = isMac ? ["mac"] : families.compactMap { Self.deviceNames[$0] }
        return devices.flatMap { ["--target-device", $0] }
    }

    var metal: Metal? {
        var seen: Set<URL> = []
        let shaders = resources.map(\.standardizedFileURL).filter { Metal.isSource($0) && seen.insert($0).inserted }
        guard !shaders.isEmpty else { return nil }
        return Metal(
            sources: shaders, sdk: sdk, minimumOS: minimumOS, settings: settings, identity: toolIdentity,
            root: sourceRoot, work: shaderWork ?? work.appending(path: "metal"))
    }

    func prepareResources() throws {
        let files = FileManager.default
        try files.createDirectory(at: resourceRoot, withIntermediateDirectories: true)
        try files.createDirectory(at: work, withIntermediateDirectories: true)
        if files.fileExists(atPath: partialPlist.path) { try files.removeItem(at: partialPlist) }

        let infoPlist = sourcePlist
        var seen: Set<URL> = []
        let inputs = resources.map(\.standardizedFileURL).filter {
            $0 != infoPlist && seen.insert($0).inserted
        }
        for input in inputs {
            let output = localizedResourceDirectory(for: input)
            switch input.pathExtension.lowercased() {
            case "xcassets", "icon":
                continue
            case "metal" where Metal.isSource(input):
                continue
            case "xcdatamodel", "xcdatamodeld":
                let ext = input.pathExtension == "xcdatamodeld" ? "momd" : "mom"
                let destination = output.appending(path: input.deletingPathExtension().lastPathComponent)
                    .appendingPathExtension(ext)
                try requireFreeDestination(destination)
                try mkdir(output)
                try processModel(input, to: destination, generate: false)
            case "storyboard", "xib":
                try compileInterface(input, to: output)
            case "xcstrings":
                try compileStringCatalog(input)
            default:
                let destination = output.appendingPathComponent(input.lastPathComponent)
                try copyResource(input, to: destination)
            }
        }
        for intent in intents {
            let output = localizedResourceDirectory(for: intent.input)
            for item in try files.contentsOfDirectory(at: intent.compiled, includingPropertiesForKeys: nil) {
                try copyResource(item, to: output.appendingPathComponent(item.lastPathComponent))
            }
        }
        for copy in copies {
            let info = try copy.source.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
            guard info.isSymbolicLink != true, (copy.folder ? info.isDirectory : info.isRegularFile) == true else {
                throw BuildError("Unexpected resource copy input \(copy.source.path)")
            }
            let folder = resourceRoot.appending(path: copy.directory)
            try copyResource(copy.source, to: folder.appending(path: copy.source.lastPathComponent))
        }
        if let metal {
            try metal.build(run: run)
            try copyResource(metal.library, to: resourceRoot.appending(path: metal.library.lastPathComponent))
        }
        if !catalogs.isEmpty { try compileAssetCatalogs() }
    }

    func finish(executable: URL?, signProduct: Bool = true, beforeSigning: () throws -> Void = {}) throws {
        guard let platform = Self.platforms[sdk] else { throw BundleBuildError.unsupportedSDK(sdk) }
        guard (executable == nil) == (packageType == "BNDL") else {
            throw BuildError("Unexpected executable configuration for \(app.lastPathComponent)")
        }
        let plist = try makeInfoPlist(platform: platform)
        if let executable {
            guard executableName != ".", executableName != "..", !executableName.contains("/") else {
                throw BundleBuildError.invalidExecutableName(executableName)
            }
            try copyResource(executable, to: executableURL)
        }
        let plistURL = infoPlistURL
        try requireFreeDestination(plistURL)
        try writePlist(plist, to: plistURL)
        if enabled("GENERATE_PKGINFO_FILE", default: packageType == "APPL") {
            let url = contents.appendingPathComponent("PkgInfo")
            let type = plist["CFBundlePackageType"] as? String ?? "????"
            let signature = plist["CFBundleSignature"] as? String ?? "????"
            try requireFreeDestination(url)
            let fields = [type, signature].map { $0.utf8.count == 4 ? $0 : "????" }
            try Data(fields.joined().utf8).write(to: url)
        }
        try beforeSigning()
        if signProduct { try sign() }
    }

    private var catalogs: [URL] {
        resources.filter { ["xcassets", "icon"].contains($0.pathExtension.lowercased()) }
    }

    private func catalogArguments() throws -> [String] {
        var arguments =
            [
                "--platform", sdk, "--minimum-deployment-target", minimumOS,
                "--development-region", value("DEVELOPMENT_LANGUAGE") ?? "en",
            ] + (try deviceArguments())
        if let bundleID = value("PRODUCT_BUNDLE_IDENTIFIER") {
            arguments += ["--bundle-identifier", bundleID]
        }
        let options = [
            ("ASSETCATALOG_COMPILER_APPICON_NAME", "--app-icon"),
            ("ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME", "--accent-color"),
            ("ASSETCATALOG_COMPILER_LAUNCHIMAGE_NAME", "--launch-image"),
            ("ASSETCATALOG_COMPILER_WIDGET_BACKGROUND_COLOR_NAME", "--widget-background-color"),
        ]
        for (setting, option) in options {
            if let name = value(setting) { arguments += [option, name] }
        }
        if enabled("ASSETCATALOG_COMPILER_INCLUDE_ALL_APPICON_ASSETS") {
            arguments.append("--include-all-app-icons")
        } else if let alternateIcons = value("ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES") {
            for name in alternateIcons.split(whereSeparator: \.isWhitespace) {
                arguments += ["--alternate-app-icon", String(name)]
            }
        }
        if packageType == "XPC!" {
            arguments += ["--enable-on-demand-resources", "NO", "--standalone-icon-behavior", "all"]
        }
        return arguments
    }

    private func compileAssetCatalogs() throws {
        let files = FileManager.default
        let scratch = try makeScratchDirectory()
        defer { try? files.removeItem(at: scratch) }
        let output = scratch.appendingPathComponent("Assets")
        try files.createDirectory(at: output, withIntermediateDirectories: true)

        let arguments = try catalogArguments()
        let compileArguments = ["--compile", output.path] + catalogs.map(\.path)
        let metadata = scratch.appendingPathComponent("AssetCatalogInfo.plist")
        try xcrun(
            "actool",
            ["--warnings", "--errors", "--notices", "--output-format", "human-readable-text", "--compress-pngs"]
                + arguments + ["--output-partial-info-plist", metadata.path] + compileArguments)
        for item in try files.contentsOfDirectory(at: output, includingPropertiesForKeys: nil) {
            try copyResource(item, to: resourceRoot.appendingPathComponent(item.lastPathComponent))
        }
        if files.fileExists(atPath: metadata.path) {
            try files.moveItem(at: metadata, to: partialPlist)
        }
    }

    func prepareSymbols() throws -> [URL] {
        var generated = try prepareAssetSymbols()
        for input in resources where codegenModels.contains(input) {
            generated += try generatedSources(excluding: generated) { scratch in
                try processModel(input, to: scratch, generate: true)
            }
        }
        if !intents.isEmpty { try mkdir(work) }
        for intent in intents {
            generated += try saveGeneratedSources(in: intent.swift, excluding: generated)
        }
        if enabled("STRING_CATALOG_GENERATE_SYMBOLS") {
            let strings = Set(
                resources.filter { $0.pathExtension.lowercased() == "xcstrings" }.map(\.standardizedFileURL))
            for input in strings.sorted(by: { $0.path < $1.path }) {
                generated += try generatedSources(excluding: generated) { scratch in
                    try xcrun(
                        "xcstringstool",
                        ["generate-symbols", input.path, "--language", "swift", "--output-directory", scratch.path])
                }
            }
        }
        return generated
    }

    private func prepareAssetSymbols() throws -> [URL] {
        guard catalogs.contains(where: { $0.pathExtension.lowercased() == "xcassets" }),
            enabled("ASSETCATALOG_COMPILER_GENERATE_ASSET_SYMBOLS", default: true)
        else { return [] }
        let files = FileManager.default
        try files.createDirectory(at: work, withIntermediateDirectories: true)
        let scratch = try makeScratchDirectory()
        defer { try? files.removeItem(at: scratch) }
        let arguments = try catalogArguments()
        let compileArguments = ["--compile", scratch.path] + catalogs.map(\.path)
        // actool's symbol generation mode does not emit Assets.car.
        let generated = scratch.appendingPathComponent("GeneratedAssetSymbols.swift")
        var symbolArguments = [
            "--output-partial-info-plist", scratch.appendingPathComponent("Partial.plist").path,
            "--generate-swift-asset-symbols", generated.path,
        ]
        if let extensions = value("ASSETCATALOG_COMPILER_GENERATE_SWIFT_ASSET_SYMBOL_EXTENSIONS") {
            symbolArguments += ["--generate-swift-asset-symbol-extensions", extensions]
        }
        try xcrun(
            "actool", ["--output-format", "human-readable-text"] + arguments + symbolArguments + compileArguments)
        return [try saveGeneratedSource(generated)]
    }

    func buildIntent(_ intent: IntentOutput) throws {
        try mkdir(intent.swift)
        try mkdir(intent.compiled)
        let prefix = value("CLASS_PREFIX").map { ["-classPrefix", $0] } ?? []
        let input = ["-input", intent.input.path, "-output"]
        try xcrun(
            "intentbuilderc",
            ["generate"] + input + [intent.swift.path] + prefix + [
                "-language", "Swift", "-swiftVersion", value("SWIFT_VERSION") ?? "5.0", "-visibility", "public",
            ])
        try xcrun("intentbuilderc", ["compile"] + input + [intent.compiled.path] + prefix)
        let name = intent.input.lastPathComponent
        guard FileManager.default.fileExists(atPath: intent.compiled.appending(path: name).path) else {
            throw BuildError("Missing compiled \(name)")
        }
    }

    private func generatedSources(excluding existing: [URL], generate: (URL) throws -> Void) throws -> [URL] {
        let files = FileManager.default
        try files.createDirectory(at: work, withIntermediateDirectories: true)
        let scratch = try makeScratchDirectory()
        defer { try? files.removeItem(at: scratch) }
        try generate(scratch)
        return try saveGeneratedSources(in: scratch, excluding: existing)
    }

    private func saveGeneratedSources(in directory: URL, excluding existing: [URL]) throws -> [URL] {
        let items = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        return try items.sorted(by: { $0.path < $1.path }).map { item in
            let destination = work.appendingPathComponent(item.lastPathComponent)
            guard !existing.contains(destination) else { throw BundleBuildError.duplicateOutput(destination.path) }
            return try saveGeneratedSource(item)
        }
    }

    private func saveGeneratedSource(_ generated: URL) throws -> URL {
        let stable = work.appendingPathComponent(generated.lastPathComponent)
        let data = try Data(contentsOf: generated)
        if (try? Data(contentsOf: stable)) != data { try data.write(to: stable, options: .atomic) }
        return stable
    }

    private func compileInterface(_ input: URL, to directory: URL) throws {
        let files = FileManager.default
        let ext = input.pathExtension.lowercased() == "storyboard" ? "storyboardc" : "nib"
        let destination = directory.appendingPathComponent(input.deletingPathExtension().lastPathComponent)
            .appendingPathExtension(ext)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        try requireFreeDestination(destination)
        let module = value("PRODUCT_MODULE_NAME") ?? plistModifier("c99extidentifier", product)
        var arguments =
            [
                "--warnings", "--errors", "--notices", "--output-format", "human-readable-text",
                "--module", module, "--minimum-deployment-target", minimumOS,
            ] + (try deviceArguments())
        if directory.lastPathComponent == "Base.lproj" {
            arguments.append("--reference-external-strings-file")
        }
        try xcrun("ibtool", arguments + ["--compile", destination.path, input.path])
    }

    private func compileStringCatalog(_ input: URL) throws {
        let files = FileManager.default
        let scratch = try makeScratchDirectory()
        defer { try? files.removeItem(at: scratch) }
        try xcrun(
            "xcstringstool",
            [
                "compile", input.path, "--output-directory", scratch.path, "--serialization-format", "binary",
            ])
        for locale in try files.contentsOfDirectory(at: scratch, includingPropertiesForKeys: nil) {
            let destination = resourceRoot.appendingPathComponent(locale.lastPathComponent)
            for item in try files.contentsOfDirectory(at: locale, includingPropertiesForKeys: nil) {
                try copyResource(item, to: destination.appendingPathComponent(item.lastPathComponent))
            }
        }
    }

    private func localizedResourceDirectory(for input: URL) -> URL {
        let components = input.deletingLastPathComponent().pathComponents
        guard let locale = components.lastIndex(where: { $0.hasSuffix(".lproj") }) else {
            return resourceRoot
        }
        return components[locale...].reduce(resourceRoot) { $0.appendingPathComponent($1) }
    }

    func copyResource(_ source: URL, to destination: URL) throws {
        let files = FileManager.default
        try requireFreeDestination(destination)
        try files.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.copyItem(at: source, to: destination)
    }

    private func requireFreeDestination(_ destination: URL) throws {
        if FileManager.default.fileExists(atPath: destination.path)
            || (try? FileManager.default.destinationOfSymbolicLink(atPath: destination.path)) != nil
        {
            throw BundleBuildError.duplicateOutput(destination.path)
        }
    }

    private func makeScratchDirectory() throws -> URL {
        let scratch = work.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        return scratch
    }

    private func xcrun(_ tool: String, _ arguments: [String]) throws {
        try run("/usr/bin/xcrun", ["--sdk", sdk, tool] + arguments)
    }

    private func makeInfoPlist(platform: Platform) throws -> [String: Any] {
        var plist: [String: Any] = [
            "CFBundleDevelopmentRegion": value("DEVELOPMENT_LANGUAGE") ?? "en",
            "CFBundleInfoDictionaryVersion": "6.0",
            "CFBundleName": product,
            "CFBundlePackageType": packageType,
            "CFBundleShortVersionString": value("MARKETING_VERSION") ?? "1.0",
            "CFBundleVersion": value("CURRENT_PROJECT_VERSION") ?? "1",
        ]
        plist["CFBundleIdentifier"] = value("PRODUCT_BUNDLE_IDENTIFIER")
        if enabled("GENERATE_INFOPLIST_FILE", default: true) {
            let prefix = "INFOPLIST_KEY_"
            for (setting, settingValue) in settings
            where setting.hasPrefix(prefix) && !setting.hasSuffix("_Generation") && !settingValue.isEmpty {
                let name = String(setting.dropFirst(prefix.count))
                // Xcode 27 does not synthesize this key for the phone simulator.
                // An explicit source plist still takes precedence below.
                if sdk == "iphonesimulator" && name == "UIFileSharingEnabled" { continue }
                let key = plistKey(name)
                plist[key] = plistSettingValue(key, settingValue)
            }
            if enabled("INFOPLIST_KEY_UILaunchScreen_Generation"), plist["UILaunchScreen"] == nil {
                plist["UILaunchScreen"] = [String: Any]()
            }
            if enabled("INFOPLIST_KEY_UIApplicationSceneManifest_Generation"),
                plist["UIApplicationSceneManifest"] == nil
            {
                plist["UIApplicationSceneManifest"] = [
                    "UIApplicationSupportsMultipleScenes": true,
                    "UISceneConfigurations": [String: Any](),
                ]
            }
        }
        if let sourcePlist {
            plist.merge(try readPlist(sourcePlist), uniquingKeysWith: { _, file in file })
        }
        if FileManager.default.fileExists(atPath: partialPlist.path) {
            for (key, value) in try readPlist(partialPlist) {
                if key == "CFBundleLocalizations", let generated = value as? [String],
                    let existing = plist[key] as? [String]
                {
                    plist[key] = Array(Set(existing + generated)).sorted()
                } else {
                    plist[key] = value
                }
            }
        }
        if enabled("INFOPLIST_EXPAND_BUILD_SETTINGS", default: true) {
            plist = plist.mapValues(expandPlistValue)
        }
        guard let identifier = plist["CFBundleIdentifier"] as? String, !identifier.isEmpty else {
            throw BundleBuildError.missingBundleIdentifier
        }
        if plist["CFBundlePackageType"] as? String != packageType {
            throw BuildError("Expected CFBundlePackageType \(packageType) for \(app.lastPathComponent)")
        }
        if packageType == "BNDL" {
            guard plist["CFBundleExecutable"] == nil else {
                throw BuildError("Unexpected CFBundleExecutable in resource bundle \(product)")
            }
        } else {
            plist["CFBundleExecutable"] = executableName
        }
        plist["CFBundleSupportedPlatforms"] = [platform.supportedPlatform]
        if isMac {
            plist["LSMinimumSystemVersion"] = minimumOS
        } else {
            plist["MinimumOSVersion"] = minimumOS
            plist["UIDeviceFamily"] = try deviceFamilies(platform)
            if sdk == "iphonesimulator", packageType == "APPL", plist["LSRequiresIPhoneOS"] == nil {
                plist["LSRequiresIPhoneOS"] = true
            }
            if sdk == "watchsimulator", packageType == "APPL" {
                if plist["WKApplication"] == nil { plist["WKApplication"] = true }
                if plist["MinimumOSVersion~ipad"] == nil { plist["MinimumOSVersion~ipad"] = "9.0" }
            }
        }
        addBuildMetadata(to: &plist)
        return plist
    }

    private func addBuildMetadata(to plist: inout [String: Any]) {
        plist["DTPlatformName"] = sdk
        let systemVersionFile = "System/Library/CoreServices/SystemVersion.plist"
        let host = try? readPlist(URL(fileURLWithPath: "/" + systemVersionFile))
        plist["BuildMachineOSBuild"] = host?["ProductBuildVersion"]
        guard let root = value("SDKROOT"), root.hasPrefix("/") else { return }
        let sdkURL = URL(fileURLWithPath: root).standardizedFileURL
        let systemVersion = try? readPlist(sdkURL.appendingPathComponent(systemVersionFile))
        let sdkVersion = value("SDK_VERSION") ?? systemVersion?["ProductVersion"] as? String
        plist["DTPlatformVersion"] = sdkVersion
        plist["DTSDKName"] = value("SDK_NAME") ?? sdkVersion.map { sdk + $0 }
        plist["DTPlatformBuild"] = systemVersion?["ProductBuildVersion"]
        plist["DTSDKBuild"] = systemVersion?["ProductBuildVersion"]
        plist["DTCompiler"] = "com.apple.compilers.llvm.clang.1_0"
        // SDKROOT is under Contents/Developer/Platforms/<name>.platform/Developer/SDKs.
        let contentsURL = (0..<6).reduce(sdkURL) { url, _ in url.deletingLastPathComponent() }
        let xcodeVersion = try? readPlist(contentsURL.appendingPathComponent("version.plist"))
        plist["DTXcodeBuild"] = xcodeVersion?["ProductBuildVersion"]
        if let version = xcodeVersion?["CFBundleShortVersionString"] as? String {
            let components = version.split(separator: ".").compactMap { Int($0) } + [0, 0, 0]
            plist["DTXcode"] = String(format: "%02d%d%d", components[0], components[1], components[2])
        }
    }

    private func plistKey(_ name: String) -> String {
        for (suffix, device) in [("_iPhone", "~iphone"), ("_iPad", "~ipad")] where name.hasSuffix(suffix) {
            return String(name.dropLast(suffix.count)) + device
        }
        return name
    }

    private func plistSettingValue(_ key: String, _ setting: String) -> Any {
        let baseKey = String(key.prefix(while: { $0 != "~" }))
        switch baseKey {
        case "UISupportedInterfaceOrientations", "UIRequiredDeviceCapabilities", "UIBackgroundModes", "UIAppFonts":
            return setting.split(whereSeparator: \.isWhitespace).map(String.init)
        case "CFBundleAllowMixedLocalizations", "LSRequiresIPhoneOS", "LSUIElement", "LSBackgroundOnly",
            "NSHighResolutionCapable",
            "NSSupportsAutomaticGraphicsSwitching", "NSRequiresAquaSystemAppearance",
            "UIApplicationSupportsIndirectInputEvents", "UIRequiresFullScreen", "UIStatusBarHidden",
            "UIViewControllerBasedStatusBarAppearance", "UIFileSharingEnabled",
            "LSSupportsOpeningDocumentsInPlace", "ITSAppUsesNonExemptEncryption", "NSSupportsLiveActivities",
            "WKApplication", "WKWatchOnly", "WKRunsIndependentlyOfCompanionApp":
            return ["YES", "TRUE", "1"].contains(setting.uppercased())
        default:
            return setting
        }
    }

    private func readPlist(_ url: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: url)
        let value = try PropertyListSerialization.propertyList(from: data, format: nil)
        guard let dictionary = value as? [String: Any] else {
            throw BundleBuildError.invalidPropertyList(url.path)
        }
        return dictionary
    }

    private func writePlist(
        _ plist: [String: Any], to url: URL, format: PropertyListSerialization.PropertyListFormat = .binary
    ) throws {
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: format, options: 0)
        try data.write(to: url, options: .atomic)
    }

    private func sign() throws {
        guard enabled("CODE_SIGNING_ALLOWED", default: true) else { return }
        // Ad hoc signatures have no Team ID, so the hardened runtime would reject the
        // embedded frameworks at launch. Xcode leaves ENABLE_HARDENED_RUNTIME out here too.
        let arguments = ["--force", "--sign", "-", "--timestamp=none"]
        let simulatedEntitlements = enabled("XBB_SIMULATED_ENTITLEMENTS")
        let source = simulatedEntitlements ? [:] : (try projectFile("CODE_SIGN_ENTITLEMENTS").map(readPlist) ?? [:])
        var entitlements = source.mapValues(expandPlistValue)
        if isMac && enabled("ENABLE_APP_SANDBOX") {
            entitlements["com.apple.security.app-sandbox"] = true
            if let access = value("ENABLE_USER_SELECTED_FILES"), ["readonly", "readwrite"].contains(access) {
                let mode = access == "readonly" ? "read-only" : "read-write"
                entitlements["com.apple.security.files.user-selected." + mode] = true
            }
        }
        if simulatedEntitlements || !entitlements.isEmpty {
            let scratch = try makeScratchDirectory()
            defer { try? FileManager.default.removeItem(at: scratch) }
            let url = scratch.appendingPathComponent("App.entitlements")
            try writePlist(entitlements, to: url, format: .xml)
            try run(
                "/usr/bin/codesign", arguments + ["--entitlements", url.path, "--generate-entitlement-der", app.path])
        } else {
            try run("/usr/bin/codesign", arguments + [app.path])
        }
    }

    func value(_ key: String) -> String? {
        guard let value = settings[key], !value.isEmpty else { return nil }
        return value
    }

    private func enabled(_ key: String, default defaultValue: Bool = false) -> Bool {
        value(key).map { ["YES", "TRUE", "1"].contains($0.uppercased()) } ?? defaultValue
    }

    private func projectFile(_ key: String) -> URL? {
        value(key).map { URL(fileURLWithPath: expand($0), relativeTo: sourceRoot).standardizedFileURL }
    }

    func expandPlistValue(_ value: Any) -> Any {
        switch value {
        case let string as String:
            return expand(string)
        case let list as [Any]:
            return list.map(expandPlistValue)
        case let dictionary as [String: Any]:
            return dictionary.mapValues(expandPlistValue)
        default:
            return value
        }
    }

    private func expand(_ string: String) -> String {
        let variable = /\$\(([^)]+)\)|\$\{([^}]+)\}/
        var result = ""
        var previous = string.startIndex
        for match in string.matches(of: variable) {
            result += string[previous..<match.range.lowerBound]
            let expression = String(match.1 ?? match.2 ?? "")
            let parts = expression.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
            let key = parts[0]
            let base =
                value(key) ?? [
                    "EXECUTABLE_NAME": executableName,
                    "PRODUCT_NAME": product,
                    "DEVELOPMENT_LANGUAGE": "en",
                    "CFBundleIdentifier": value("PRODUCT_BUNDLE_IDENTIFIER") ?? "",
                    "AppIdentifierPrefix": value("DEVELOPMENT_TEAM").map { $0 + "." } ?? "",
                    "TeamIdentifierPrefix": value("DEVELOPMENT_TEAM").map { $0 + "." } ?? "",
                ][key] ?? ""
            result += parts.dropFirst().reduce(base) { plistModifier($1, $0) }
            previous = match.range.upperBound
        }
        result += string[previous...]
        return result
    }

    private func plistModifier(_ modifier: String, _ string: String) -> String {
        switch modifier {
        case "rfc1034identifier":
            return string.replacingOccurrences(of: "[^A-Za-z0-9-]", with: "-", options: .regularExpression)
        case "identifier", "c99extidentifier":
            let result = string.replacingOccurrences(of: "[^A-Za-z0-9_]", with: "_", options: .regularExpression)
            return result.first?.isNumber == true ? "_" + result : result
        case "lower":
            return string.lowercased()
        case "upper":
            return string.uppercased()
        default:
            return modifier.hasPrefix("default=") && string.isEmpty ? String(modifier.dropFirst(8)) : string
        }
    }
}

private enum BundleBuildError: LocalizedError, CustomStringConvertible {
    case duplicateOutput(String)
    case invalidDeviceFamily(String, String)
    case invalidExecutableName(String)
    case invalidPropertyList(String)
    case missingBundleIdentifier
    case unsupportedSDK(String)

    var errorDescription: String? { description }

    var description: String {
        switch self {
        case .duplicateOutput(let path): "Multiple bundle inputs produce \(path)."
        case .invalidDeviceFamily(let value, let sdk): "TARGETED_DEVICE_FAMILY '\(value)' is invalid for \(sdk)."
        case .invalidExecutableName(let name): "EXECUTABLE_NAME '\(name)' must be a file name."
        case .invalidPropertyList(let path): "Expected a property-list dictionary at \(path)."
        case .missingBundleIdentifier: "Set PRODUCT_BUNDLE_IDENTIFIER or add CFBundleIdentifier to Info.plist."
        case .unsupportedSDK(let sdk): "Unsupported app bundle SDK '\(sdk)'."
        }
    }
}
