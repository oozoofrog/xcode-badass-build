import Foundation

public enum CLI {
    public static func usageText() -> String {
        """
        eyebuild — build output lives in /Volumes/InternalFast/build/<project>/<purpose>

          eyebuild dir <purpose>                 create the directory and print its path
          eyebuild xcodebuild <purpose> -- ...   run xcodebuild with -derivedDataPath, SYMROOT, OBJROOT,
                                                 DSTROOT, SHARED_PRECOMPS_DIR (and -resultBundlePath for test
                                                 actions) inside the directory; values you pass win
          eyebuild swift <purpose> -- ...        run `swift <args>` with --scratch-path inside the directory
          eyebuild run <purpose> -- <command>    run any command with EYEBUILD_DIR, CARGO_TARGET_DIR,
                                                 and pooled Go cache exported
          eyebuild list [--all] [--json]         directories for this project (or every project) with sizes
          eyebuild rm <purpose> [...]            delete directories of this project
          eyebuild prune [--days N] [--all]      delete managed directories not used for N days (default 3)
          eyebuild usage [--json]                free space and the largest managed directories
          eyebuild clean [--dry-run]             apply the cleaning schedule now (also runs in background)
          eyebuild lock <label> -- <command>     run a command while holding the build lock (or project seat)
          eyebuild lock status [--json]          show who holds the build lock, seats and running build processes
          eyebuild seat [list] [--json]          list dedicated build seats and their lock state
          eyebuild seat add <seat> [project ...] assign project(s) to an independent build seat
          eyebuild seat rm <project ...>|--seat <seat>
                                                 remove project(s) or an entire seat mapping
          eyebuild xcode-check <container> [scheme] [--json]
                                                 print where Xcode/xcodebuild will put build products for this
                                                 .xcodeproj/.xcworkspace; exit 3 if outside build volume or
                                                 inside the source tree
          eyebuild xcode-pin <container>         write this checkout's own Xcode workspace settings (git-ignored
                                                 xcuserdata) so Xcode builds it under /Volumes/InternalFast/build;
                                                 Xcode's global preferences are not changed

        Agentic observability & build improvement:
          eyebuild status [--json]               live lock holder, waiters, external builds, hygiene, thrash alerts
          eyebuild last [purpose] [--errors|--warnings|--log N] [--json]
                                                 last run summary, deduped errors, warning codes, saved log
          eyebuild history [--all] [-n 20] [--json]
                                                 recent build runs with duration, lock wait, warm/cold, exit
          eyebuild insights [--all] [--days 14] [--json]
                                                 ranked build-improvement findings (thrash, cold-cache tax,
                                                 lock hotspots, regressions, warning growth)
          eyebuild doctor [--fix] [--json]       verify volume mount, LaunchAgent, lock files, leaks, caches

        Build lock: xcodebuild, swift and run take the machine-wide lock (/Volumes/InternalFast/build/.locks/global-build.lock)
        for their whole run, so builds from every session and project run one at a time. Read-only queries
        (--show-bin-path, -list, -showBuildSettings, etc.) bypass the global mutex. Set EYEBUILD_NO_GLOBAL_LOCK=1 to skip it.

        Options: -p, --project NAME   override the project name (default: the Git repository name)
                 --seat NAME          override the build seat (default: seats.json mapping or global)
        Only directories created by eyebuild are ever deleted. If /Volumes/InternalFast is not mounted the
        command fails instead of writing to the internal disk (unless EYEBUILD_ROOT is explicitly set).
        """
    }

    public static func parse(_ rawArgs: [String]) throws -> ParsedCLI {
        // Legacy-exact global option extraction: -p/--project and --seat anywhere BEFORE the first literal `--`.
        var projectOverride: String?
        var seatOverride: String?
        var args: [String] = []
        var i = 0
        while i < rawArgs.count {
            let tok = rawArgs[i]
            if tok == "--" {
                args.append(contentsOf: rawArgs[i...])
                break
            } else if tok == "-p" || tok == "--project" {
                guard i + 1 < rawArgs.count else {
                    throw EyebuildError.usage("--project needs a name")
                }
                let val = rawArgs[i + 1]
                guard !val.isEmpty else {
                    throw EyebuildError.usage("--project needs a name")
                }
                projectOverride = val
                i += 2
            } else if tok == "--seat", rawArgs.first != "seat", !(args.first == "seat" && args.count >= 2 && args[1] == "rm") {
                guard i + 1 < rawArgs.count else {
                    throw EyebuildError.usage("--seat needs a name")
                }
                let val = rawArgs[i + 1]
                guard !val.isEmpty else {
                    throw EyebuildError.usage("--seat needs a name")
                }
                seatOverride = val
                i += 2
            } else {
                args.append(tok)
                i += 1
            }
        }

        func parsed(_ command: Command, noCache: Bool = false) -> ParsedCLI {
            ParsedCLI(projectOverride: projectOverride, seatOverride: seatOverride, command: command, noCache: noCache)
        }

        guard let cmd = args.first else {
            return parsed(.help)
        }
        let rest = Array(args.dropFirst())

        switch cmd {
        case "help", "-h", "--help":
            return parsed(.help)

        case "dir":
            guard rest.count == 1 else {
                throw EyebuildError.usage("usage: eyebuild dir <purpose>")
            }
            return parsed(.dir(purpose: rest[0]))

        case "xcodebuild":
            let (purpose, childArgs) = try splitPurposeAndRest(rest)
            guard !childArgs.isEmpty else {
                throw EyebuildError.usage("usage: eyebuild xcodebuild <purpose> -- <xcodebuild args...>")
            }
            return parsed(.xcodebuild(purpose: purpose, args: childArgs))

        case "swift":
            let (purpose, childArgs) = try splitPurposeAndRest(rest)
            guard !childArgs.isEmpty else {
                throw EyebuildError.usage("usage: eyebuild swift <purpose> -- build|test|run ...")
            }
            return parsed(.swift(purpose: purpose, args: childArgs))

        case "run":
            let (purpose, childArgs) = try splitPurposeAndRest(rest)
            guard !childArgs.isEmpty else {
                throw EyebuildError.usage("usage: eyebuild run <purpose> -- <command>")
            }
            return parsed(.run(purpose: purpose, args: childArgs))

        case "list":
            var all = false
            var json = false
            for tok in rest {
                switch tok {
                case "--all": all = true
                case "--json": json = true
                default: throw EyebuildError.usage("unknown option '\(tok)' for list")
                }
            }
            return parsed(.list(all: all, json: json))

        case "rm":
            guard !rest.isEmpty else {
                throw EyebuildError.usage("usage: eyebuild rm <purpose> [...]")
            }
            return parsed(.rm(purposes: rest))

        case "prune":
            var days = 3
            var all = false
            var idx = 0
            while idx < rest.count {
                switch rest[idx] {
                case "--days":
                    guard idx + 1 < rest.count, let n = parseStrictNonNegativeInt(rest[idx + 1]) else {
                        throw EyebuildError.usage("--days needs a number")
                    }
                    days = n
                    idx += 2
                case "--all":
                    all = true
                    idx += 1
                default:
                    throw EyebuildError.usage("unknown option '\(rest[idx])'")
                }
            }
            return parsed(.prune(days: days, all: all))

        case "usage":
            var json = false
            for tok in rest {
                if tok == "--json" {
                    json = true
                } else {
                    throw EyebuildError.usage("unknown option '\(tok)' for usage")
                }
            }
            return parsed(.usage(json: json))

        case "clean":
            // P0.6: strict option parsing — never treat unknown flags as live deletion!
            var dryRun = false
            var background = false
            for tok in rest {
                switch tok {
                case "--dry-run": dryRun = true
                case "--background": background = true
                default: throw EyebuildError.usage("unknown option '\(tok)' for clean (expected --dry-run)")
                }
            }
            return parsed(.clean(dryRun: dryRun, background: background))

        case "lock":
            guard let first = rest.first else {
                throw EyebuildError.usage("usage: eyebuild lock <label> -- <command> | eyebuild lock status")
            }
            if first == "status" {
                var json = false
                for tok in rest.dropFirst() {
                    if tok == "--json" {
                        json = true
                    } else {
                        throw EyebuildError.usage("unknown option '\(tok)' for lock status")
                    }
                }
                return parsed(.lockStatus(json: json))
            }
            let (label, childArgs) = try splitPurposeAndRest(rest, missingMsg: "usage: eyebuild lock <label> -- <command> | eyebuild lock status")
            guard !childArgs.isEmpty else {
                throw EyebuildError.usage("usage: eyebuild lock <label> -- <command>")
            }
            return parsed(.lockRun(label: label, args: childArgs))

        case "seat":
            guard let sub = rest.first else {
                return parsed(.seatList(json: false))
            }
            let tail = Array(rest.dropFirst())
            switch sub {
            case "list":
                var json = false
                for tok in tail {
                    if tok == "--json" { json = true }
                    else { throw EyebuildError.usage("unknown option '\(tok)' for seat list") }
                }
                return parsed(.seatList(json: json))
            case "add":
                guard let seat = tail.first, !seat.isEmpty, !seat.hasPrefix("-") else {
                    throw EyebuildError.usage("usage: eyebuild seat add <seat> [project ...]")
                }
                let projects = Array(tail.dropFirst())
                for p in projects where p.hasPrefix("-") {
                    throw EyebuildError.usage("unknown option '\(p)' for seat add")
                }
                return parsed(.seatAdd(seat: seat, projects: projects))
            case "rm":
                var targetSeat: String?
                var projects: [String] = []
                var idx = 0
                while idx < tail.count {
                    let tok = tail[idx]
                    if tok == "--seat" {
                        guard idx + 1 < tail.count, !tail[idx + 1].isEmpty else {
                            throw EyebuildError.usage("--seat needs a name")
                        }
                        targetSeat = tail[idx + 1]
                        idx += 2
                    } else if tok.hasPrefix("-") {
                        throw EyebuildError.usage("unknown option '\(tok)' for seat rm")
                    } else {
                        projects.append(tok)
                        idx += 1
                    }
                }
                guard targetSeat != nil || !projects.isEmpty else {
                    throw EyebuildError.usage("usage: eyebuild seat rm <project ...> | eyebuild seat rm --seat <seat>")
                }
                return parsed(.seatRemove(projects: projects, seat: targetSeat))
            default:
                throw EyebuildError.usage("usage: eyebuild seat [list] [--json] | add <seat> [project ...] | rm <project ...>|--seat <seat>")
            }

        case "xcode-check":
            var noCache = false
            var json = false
            var positional: [String] = []
            for tok in rest {
                if tok == "--json" {
                    json = true
                } else if tok == "--no-cache" {
                    noCache = true
                } else if tok.hasPrefix("-") {
                    throw EyebuildError.usage("unknown option '\(tok)' for xcode-check")
                } else {
                    positional.append(tok)
                }
            }
            guard !positional.isEmpty, positional.count <= 2 else {
                throw EyebuildError.usage("usage: eyebuild xcode-check <project.xcodeproj|workspace.xcworkspace> [scheme]")
            }
            return parsed(
                .xcodeCheck(
                    container: positional[0],
                    scheme: positional.count == 2 ? positional[1] : nil,
                    json: json
                ),
                noCache: noCache
            )

        case "xcode-pin":
            guard rest.count == 1 else {
                throw EyebuildError.usage("usage: eyebuild xcode-pin <project.xcodeproj|workspace.xcworkspace>")
            }
            return parsed(.xcodePin(container: rest[0]))

        case "status":
            var json = false
            for tok in rest {
                if tok == "--json" {
                    json = true
                } else {
                    throw EyebuildError.usage("unknown option '\(tok)' for status")
                }
            }
            return parsed(.status(json: json))

        case "last":
            var purpose: String?
            var mode: LastViewMode = .summary
            var logLines = 80
            var json = false
            var idx = 0
            while idx < rest.count {
                let tok = rest[idx]
                switch tok {
                case "--errors":
                    mode = .errors
                    idx += 1
                case "--warnings":
                    mode = .warnings
                    idx += 1
                case "--log":
                    mode = .log
                    if idx + 1 < rest.count, let n = parseStrictNonNegativeInt(rest[idx + 1]), n > 0 {
                        logLines = n
                        idx += 2
                    } else {
                        idx += 1
                    }
                case "--json":
                    json = true
                    idx += 1
                default:
                    if tok.hasPrefix("-") {
                        throw EyebuildError.usage("unknown option '\(tok)' for last")
                    }
                    guard purpose == nil else {
                        throw EyebuildError.usage("usage: eyebuild last [purpose] [--errors|--warnings|--log N] [--json]")
                    }
                    purpose = tok
                    idx += 1
                }
            }
            return parsed(.last(purpose: purpose, mode: mode, logLines: logLines, json: json))

        case "history":
            var all = false
            var limit = 20
            var json = false
            var idx = 0
            while idx < rest.count {
                switch rest[idx] {
                case "--all":
                    all = true
                    idx += 1
                case "-n", "--limit":
                    guard idx + 1 < rest.count, let n = parseStrictNonNegativeInt(rest[idx + 1]), n > 0 else {
                        throw EyebuildError.usage("-n needs a positive number")
                    }
                    limit = n
                    idx += 2
                case "--json":
                    json = true
                    idx += 1
                default:
                    throw EyebuildError.usage("unknown option '\(rest[idx])' for history")
                }
            }
            return parsed(.history(all: all, limit: limit, json: json))

        case "insights":
            var all = false
            var days = 14
            var json = false
            var idx = 0
            while idx < rest.count {
                switch rest[idx] {
                case "--all":
                    all = true
                    idx += 1
                case "--days":
                    guard idx + 1 < rest.count, let n = parseStrictNonNegativeInt(rest[idx + 1]), n > 0 else {
                        throw EyebuildError.usage("--days needs a positive number")
                    }
                    days = n
                    idx += 2
                case "--json":
                    json = true
                    idx += 1
                default:
                    throw EyebuildError.usage("unknown option '\(rest[idx])' for insights")
                }
            }
            return parsed(.insights(all: all, days: days, json: json))

        case "doctor":
            var fix = false
            var json = false
            for tok in rest {
                switch tok {
                case "--fix": fix = true
                case "--json": json = true
                default: throw EyebuildError.usage("unknown option '\(tok)' for doctor")
                }
            }
            return parsed(.doctor(fix: fix, json: json))

        default:
            throw EyebuildError.unknownCommand(cmd)
        }
    }

    private static func splitPurposeAndRest(_ tokens: [String], missingMsg: String = "missing <purpose>") throws -> (String, [String]) {
        guard let first = tokens.first else {
            throw EyebuildError.usage(missingMsg)
        }
        var rest = Array(tokens.dropFirst())
        if rest.first == "--" {
            rest.removeFirst()
        }
        return (first, rest)
    }

    private static func parseStrictNonNegativeInt(_ raw: String) -> Int? {
        guard !raw.isEmpty, raw.allSatisfy({ $0 >= "0" && $0 <= "9" }) else { return nil }
        return Int(raw)
    }
}

extension Command {
    var isHostReadOnly: Bool {
        switch self {
        case .help, .status, .list, .usage, .last, .history, .insights, .doctor(fix: false, json: _), .lockStatus, .seatList:
            return true
        default: return false
        }
    }
}
