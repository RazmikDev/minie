import Foundation
import MinieCore

/// What a command would do, read off its program and arguments (or a shell line) by fixed rules; the model never
/// classifies (spec §19). Three levels:
/// - `readOnly`: a program macOS ships that only reads (ls, cat, grep, git status, …), with arguments that keep it
///   that way. It runs inside `CommandSandbox`, so a wrong guess still cannot write or use the network. Its effects
///   are local reads of the paths it names and the folder it runs in: allowed inside the workspace, asked outside.
/// - `risky`: everything else. Privileged execution plus what the arguments show (deletes, writes, hosts), with the
///   reasons the approval prompt names. Runs after approval, unsandboxed.
/// - `prohibited`: no place in an assistant's work (erasing disks, deleting the home folder, sudo). `CallVetting`
///   refuses these from the model; any that reach a command tool anyway are approved once each.
public struct CommandAssessment: Hashable, Sendable {
    public enum Level: Int, Hashable, Sendable, Comparable {
        case readOnly, risky, prohibited

        public static func < (lhs: Level, rhs: Level) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    public var level: Level
    public var effects: ToolEffects
    /// Variables added to the child's environment when it runs sandboxed (Git's configuration hardening).
    public var environment: [String: String] = [:]

    public var reasons: [String] { effects.reasons }
}

public enum CommandClassifier {
    /// Folders protected by System Integrity Protection: a program found here is the one macOS ships, so its name
    /// says what it does. A program of the same name elsewhere on PATH could do anything.
    static let systemFolders: Set<String> = ["/bin", "/sbin", "/usr/bin", "/usr/sbin"]

    /// Assesses an executable + argument invocation. `executable` is the resolved path.
    public static func assess(executable: String, arguments: [String], workingDirectory: String) -> CommandAssessment {
        let directory = CanonicalPath.resolved(workingDirectory)
        return finish(stage(executable: executable, arguments: arguments, directory: directory), directory: directory)
    }

    /// Assesses a shell command line as `/bin/sh -c` would run it. Shell features whose effect cannot be read off
    /// the text (variables, substitutions, subshells, here-documents, background jobs) make it unknown.
    public static func assess(shellLine: String, workingDirectory: String) -> CommandAssessment {
        let directory = CanonicalPath.resolved(workingDirectory)
        let parsed = ShellLine.parse(shellLine)
        if !parsed.dynamicFeatures.isEmpty || parsed.commands.isEmpty {
            let features = parsed.dynamicFeatures.isEmpty ? ["an empty command"] : parsed.dynamicFeatures
            return CommandAssessment(level: .risky, effects: .unknown(
                paths: [directory],
                reasons: ["uses \(features.joined(separator: ", ")), so what it does cannot be checked in advance"]
            ))
        }
        var combined = Stage(level: .readOnly)
        var current = directory
        for command in parsed.commands {
            var stage = Stage(level: .readOnly)
            if let program = command.words.first {
                if program.globbed {
                    stage = Stage(level: .risky, unknown: true, reasons: ["picks the program to run from a wildcard"])
                } else if let builtin = shellBuiltin(program.text, arguments: command.words.dropFirst().map(\.text), directory: &current) {
                    stage = builtin
                } else if let executable = ProcessEnvironment.resolve(program.text, path: ProcessEnvironment.minimal()["PATH"], relativeTo: current) {
                    let arguments = command.words.dropFirst().map { $0.globbed ? globFolder($0.text) : $0.text }
                    stage = self.stage(executable: executable, arguments: arguments, directory: current)
                    // A wildcard reads (or changes) whatever matches in its folder, existing yet or not.
                    stage.paths += command.words.dropFirst().filter(\.globbed).map { CanonicalPath.resolved(globFolder($0.text), relativeTo: current) }
                } else {
                    stage = Stage(level: .risky, reasons: ["runs \(program.text), which was not found"])
                }
            }
            for redirect in command.redirects {
                let target = CanonicalPath.resolved(redirect.target, relativeTo: current)
                switch redirect.kind {
                case .read:
                    stage.paths.append(target)
                case .write:
                    guard !harmlessTargets.contains(redirect.target) else { continue }
                    stage.raise(to: .risky)
                    stage.effects.insert(.localMutation)
                    stage.paths.append(target)
                    stage.reasons.append("writes \(redirect.target)")
                }
            }
            combined.merge(stage)
        }
        return finish(combined, directory: directory)
    }

    // MARK: Stages

    /// What one program invocation does, before the sandbox decision.
    struct Stage {
        var level: CommandAssessment.Level
        var effects: EffectSet = []
        var paths: [String] = []
        var hosts: [String] = []
        var unknown = false
        var reasons: [String] = []
        var environment: [String: String] = [:]

        mutating func raise(to level: CommandAssessment.Level) { self.level = max(self.level, level) }

        mutating func merge(_ other: Stage) {
            raise(to: other.level)
            effects.formUnion(other.effects)
            paths += other.paths
            hosts += other.hosts
            unknown = unknown || other.unknown
            reasons += other.reasons
            environment.merge(other.environment) { current, _ in current }
        }
    }

    private static func finish(_ stage: Stage, directory: String) -> CommandAssessment {
        let paths = unique([directory] + stage.paths)
        let reasons = unique(stage.reasons)
        if stage.level == .readOnly, !stage.unknown {
            guard CommandSandbox.isAvailable else {
                return CommandAssessment(level: .risky, effects: ToolEffects(
                    effects: .privilegedExecution, paths: paths,
                    reasons: ["the read-only sandbox (sandbox-exec) is not available, so it cannot be confined"]
                ))
            }
            return CommandAssessment(
                level: .readOnly,
                effects: ToolEffects(effects: .localRead, paths: paths, reasons: ["runs sandboxed: it cannot change files or use the network"]),
                environment: stage.environment
            )
        }
        let effects = stage.effects.union(.privilegedExecution)
        // With the sandbox, offline mode runs an approved command with the network denied.
        let confinable = CommandSandbox.isAvailable
        let toolEffects = stage.unknown
            ? ToolEffects.unknown(paths: paths, hosts: unique(stage.hosts), reasons: reasons, networkConfinable: confinable)
            : ToolEffects(effects: effects, paths: paths, hosts: unique(stage.hosts), reasons: reasons, networkConfinable: confinable)
        return CommandAssessment(level: max(stage.level, .risky), effects: toolEffects)
    }

    static func stage(executable: String, arguments: [String], directory: String) -> Stage {
        let name = (executable as NSString).lastPathComponent
        let isSystem = systemFolders.contains((executable as NSString).deletingLastPathComponent)
        let words = Arguments(arguments)

        if let prohibited = prohibition(name, words, directory: directory) {
            return Stage(level: .prohibited, effects: [.destructive], unknown: true, reasons: [prohibited])
        }
        if isSystem, let reading = readOnlyRule(name, words, directory: directory) {
            return reading
        }
        if let known = riskRule(name, words, directory: directory) {
            return known
        }
        if ExecTool.isInterpreter(name) {
            return Stage(level: .risky, unknown: true, reasons: ["runs a script or another program (\(name)); what it does cannot be checked in advance"])
        }
        return Stage(level: .risky, paths: words.pathCandidates(in: directory), reasons: [
            "runs \(isSystem ? name : executable), which can read, change or send anything you can",
        ])
    }

    // MARK: Prohibited

    /// Folders whose deletion (or recursive permission change) is never an assistant's job.
    private static let protectedFolders: Set<String> = [
        "/", "/System", "/Library", "/Applications", "/Users", "/usr", "/bin", "/sbin", "/etc", "/var", "/private",
        "/opt", "/Volumes", "/cores",
    ]

    private static func prohibition(_ name: String, _ words: Arguments, directory: String) -> String? {
        switch name {
        case "sudo", "su", "doas", "login", "passwd", "dscl", "dseditgroup", "sysadminctl":
            return "runs as administrator or changes user accounts"
        case "shutdown", "reboot", "halt":
            return "shuts down or restarts the Mac"
        case "csrutil", "nvram", "bless", "fdisk", "gpt", "pdisk", "asr":
            return "changes startup, disk or security settings"
        case "diskutil":
            let erasing = ["erase", "partition", "reformat", "zero", "secure", "delete", "split", "merge", "resize", "apfs", "cs", "ar", "unmountdisk", "eject"]
            if let verb = words.positional.first?.lowercased(), erasing.contains(where: { verb.hasPrefix($0) }) {
                return "erases, repartitions or unmounts disks"
            }
        case "dd":
            if words.all.contains(where: { $0.hasPrefix("of=/dev/") }) { return "writes directly to a disk" }
        case "security":
            if words.all.contains(where: { $0.hasPrefix("find-") || $0.hasPrefix("dump") || $0 == "export" }) {
                return "reveals saved passwords or keys"
            }
        case "spctl":
            if words.all.contains(where: { $0.contains("disable") }) { return "turns off Gatekeeper" }
        default:
            break
        }
        if name.hasPrefix("mkfs") || name.hasPrefix("newfs") { return "formats a disk" }
        if ["rm", "chmod", "chown", "chgrp", "chflags"].contains(name), words.flags.contains(where: isRecursiveFlag) {
            // chmod and friends take the mode or owner first.
            for target in name == "rm" ? words.positional : Array(words.positional.dropFirst()) {
                let path = CanonicalPath.resolved(target, relativeTo: directory)
                if let reason = protectedTarget(path, directory: directory) {
                    return name == "rm" ? "deletes \(reason)" : "changes the permissions of \(reason)"
                }
            }
        }
        return nil
    }

    private static func isRecursiveFlag(_ flag: String) -> Bool {
        flag == "--recursive" || (!flag.hasPrefix("--") && (flag.contains("r") || flag.contains("R")))
    }

    /// The home folder, a system folder, the current folder, or a folder containing it.
    private static func protectedTarget(_ path: String, directory: String) -> String? {
        let home = CanonicalPath.resolved(FileManager.default.homeDirectoryForCurrentUser.path(percentEncoded: false))
        if path == home { return "the home folder" }
        if protectedFolders.contains(path) || (path.hasPrefix("/System/") || path.hasPrefix("/usr/") && !path.hasPrefix("/usr/local/")) {
            return "a system folder (\(path))"
        }
        if PathScope.contains(path, directory) { return path == directory ? "the current folder" : "a folder containing the current folder (\(path))" }
        if (path as NSString).deletingLastPathComponent == home, !path.hasPrefix(home + "/.") { return "a top-level folder of the home folder (\(path))" }
        return nil
    }

    // MARK: Read-only system programs

    /// System programs that only read, whatever their flags (the sandbox covers a flag missed here).
    private static let readers: Set<String> = [
        "cat", "head", "tail", "wc", "pwd", "echo", "printf", "whoami", "id", "groups", "uname", "sw_vers", "which",
        "whereis", "file", "stat", "du", "df", "ls", "basename", "dirname", "realpath", "readlink", "cut", "tr", "nl",
        "fold", "rev", "cmp", "diff", "comm", "join", "paste", "expand", "unexpand", "column", "grep", "egrep", "fgrep",
        "md5", "shasum", "cksum", "sum", "strings", "otool", "nm", "hexdump", "od", "look", "locale", "getconf", "true",
        "false", "test", "expr", "seq", "sleep", "cal", "printenv", "uptime", "vm_stat", "system_profiler", "ioreg",
        "ps", "jq", "mdls", "hostinfo", "pagesize", "zcat", "bzcat", "xzcat", "man", "whatis", "apropos",
    ]

    private static func readOnlyRule(_ name: String, _ words: Arguments, directory: String) -> Stage? {
        let paths = words.pathCandidates(in: directory)
        let reading = Stage(level: .readOnly, effects: .localRead, paths: paths)
        switch name {
        case _ where readers.contains(name):
            return reading
        case "date":
            return words.flags.contains("-j") || words.positional.allSatisfy({ $0.hasPrefix("+") }) ? reading : nil
        case "hostname":
            return words.positional.isEmpty ? reading : nil
        case "sysctl":
            return words.flags.contains("-w") || words.all.contains(where: { $0.contains("=") }) ? nil : reading
        case "sort":
            return words.flags.contains(where: { $0 == "-o" || $0.hasPrefix("--output") }) ? nil : reading
        case "uniq", "xxd":
            return words.positional.count >= 2 || words.flags.contains("-r") ? nil : reading
        case "find":
            let acting = ["-exec", "-execdir", "-ok", "-okdir", "-delete", "-fprint", "-fprint0", "-fprintf", "-fls"]
            return words.all.contains(where: acting.contains) ? nil : reading
        case "mdfind":
            // Spotlight searches the whole disk unless limited to a folder.
            if let index = words.all.firstIndex(of: "-onlyin"), index + 1 < words.all.count {
                return Stage(level: .readOnly, effects: .localRead, paths: [CanonicalPath.resolved(words.all[index + 1], relativeTo: directory)])
            }
            return Stage(level: .readOnly, effects: .localRead, paths: ["/"])
        case "plutil":
            return ["-p", "-lint", "-help"].contains(words.flags.first ?? "") ? reading : nil
        case "defaults":
            return ["read", "read-type", "domains", "find"].contains(words.positional.first ?? "") ? reading : nil
        case "pmset":
            return words.flags.first == "-g" ? reading : nil
        case "lipo":
            let inspecting: Set<String> = ["-info", "-archs", "-detailed_info", "-verify_arch"]
            return !words.flags.isEmpty && words.flags.allSatisfy(inspecting.contains) ? reading : nil
        case "codesign":
            let signing = words.flags.contains { $0 == "-s" || $0 == "-f" || $0.hasPrefix("--sign") || $0.hasPrefix("--remove") || $0.hasPrefix("--force") }
            return signing ? nil : reading
        case "top":
            return words.flags.contains("-l") ? reading : nil
        case "git":
            return gitReadRule(words, reading: reading)
        default:
            return nil
        }
    }

    /// `git` subcommands that only inspect. Configuration-triggered programs (pager, fsmonitor, hooks, external
    /// diff, credential helpers) are switched off through the environment (`GitWords.configEnvironment`).
    private static func gitReadRule(_ words: Arguments, reading: Stage) -> Stage? {
        let all = words.all
        // `-c key=value` can point Git at any program.
        if all.contains("-c") || all.contains(where: { $0.hasPrefix("--exec-path") || $0.hasPrefix("--config-env") }) { return nil }
        guard let subcommand = GitWords.subcommand(all) else { return nil }
        let rest = GitWords.after(subcommand, in: all)
        let restFlags = rest.filter { $0.hasPrefix("-") }
        let restPositional = rest.filter { !$0.hasPrefix("-") }
        let inspecting: Bool
        switch subcommand {
        case "status", "log", "diff", "show", "rev-parse", "ls-files", "ls-tree", "cat-file", "describe", "blame",
             "shortlog", "grep", "whatchanged", "count-objects", "for-each-ref", "name-rev", "merge-base", "var",
             "version", "help", "rev-list", "show-ref", "check-ignore", "check-attr":
            inspecting = true
        case "branch", "tag":
            let listing: Set<String> = ["-a", "-r", "-v", "-vv", "-l", "--list", "--show-current", "--all", "--remotes", "--contains", "--merged", "--no-merged", "--sort", "-n"]
            inspecting = restPositional.isEmpty && restFlags.allSatisfy { flag in listing.contains(flag) || flag.hasPrefix("--sort=") || flag.hasPrefix("--format=") }
        case "remote":
            inspecting = rest.isEmpty || rest == ["-v"] || rest.first == "get-url"
        case "config":
            let reading: Set<String> = ["--get", "--get-all", "--get-regexp", "--list", "-l", "--show-origin", "--show-scope", "--name-only"]
            inspecting = restFlags.contains(where: reading.contains)
        case "stash":
            inspecting = ["list", "show"].contains(restPositional.first ?? "")
        case "reflog":
            inspecting = restPositional.first.map { $0 == "show" } ?? true
        default:
            inspecting = false
        }
        guard inspecting else { return nil }
        var stage = reading
        stage.environment = GitWords.configEnvironment
        return stage
    }

    // MARK: Risky programs with known effects

    private static let deleters: Set<String> = ["rm", "rmdir", "unlink", "srm"]
    private static let writers: Set<String> = [
        "mv", "cp", "ln", "touch", "mkdir", "chmod", "chown", "chgrp", "chflags", "xattr", "tee", "install", "ditto",
        "tar", "unzip", "zip", "gzip", "gunzip", "bzip2", "bunzip2", "xz", "unxz", "patch", "truncate", "mkfile", "dd",
        "sed", "iconv", "split", "csplit",
    ]
    private static let networkers: Set<String> = [
        "curl", "wget", "ssh", "scp", "sftp", "ftp", "telnet", "nc", "ncat", "ping", "ping6", "traceroute", "dig",
        "nslookup", "host", "whois", "rsync", "http", "https", "aria2c", "openssl", "networkQuality",
    ]
    private static let packageManagers: Set<String> = ["brew", "npm", "pnpm", "yarn", "bun", "pip", "pip3", "pipx", "uv", "gem", "cargo", "go", "port", "mas", "softwareupdate"]
    private static let installVerbs: Set<String> = [
        "install", "i", "add", "ci", "update", "upgrade", "uninstall", "remove", "rm", "reinstall", "tap", "untap",
        "link", "unlink", "cleanup", "publish", "get", "sync", "fetch", "outdated",
    ]

    private static func riskRule(_ name: String, _ words: Arguments, directory: String) -> Stage? {
        let paths = words.pathCandidates(in: directory)
        if deleters.contains(name) {
            return Stage(level: .risky, effects: [.destructive, .localMutation], paths: paths, reasons: ["deletes \(listed(words.positional))"])
        }
        if name == "git" { return gitRiskRule(words, paths: paths) }
        if name == "find" {
            if words.all.contains("-delete") {
                return Stage(level: .risky, effects: [.destructive, .localMutation], paths: paths, reasons: ["deletes the files it finds"])
            }
            return Stage(level: .risky, paths: paths, unknown: true, reasons: ["runs a program or writes a file for each file it finds"])
        }
        if networkers.contains(name) { return networkRule(name, words, paths: paths) }
        if writers.contains(name) {
            if name == "sed", !words.flags.contains(where: { $0.hasPrefix("-i") || $0 == "--in-place" }) {
                return Stage(level: .risky, paths: paths, reasons: ["runs sed, whose script can write files or run commands"])
            }
            return Stage(level: .risky, effects: .localMutation, paths: paths, reasons: ["changes files (\(listed(words.positional)))"])
        }
        if packageManagers.contains(name) {
            let verb = words.positional.first ?? ""
            if installVerbs.contains(verb) || name == "softwareupdate" || name == "mas" {
                return Stage(level: .risky, effects: [.localMutation, .externalRetrieval], paths: paths, reasons: ["installs, updates or removes software with \(name) (uses the network)"])
            }
            return Stage(level: .risky, paths: paths, reasons: ["runs \(name), which can run package scripts"])
        }
        switch name {
        case "kill", "killall", "pkill":
            return Stage(level: .risky, effects: .destructive, reasons: ["stops running processes"])
        case "launchctl":
            return Stage(level: .risky, effects: .localMutation, reasons: ["can start, stop or change background services"])
        case "osascript", "open", "shortcuts", "automator":
            return Stage(level: .risky, unknown: true, reasons: ["hands control to another app, which decides what happens"])
        default:
            return nil
        }
    }

    private static func networkRule(_ name: String, _ words: Arguments, paths: [String]) -> Stage {
        let hosts = words.hosts(for: name)
        var stage = Stage(level: .risky, effects: .externalRetrieval, paths: paths, hosts: hosts)
        stage.reasons.append(hosts.isEmpty ? "uses the network" : "contacts \(hosts.joined(separator: ", "))")
        let all = words.all
        switch name {
        case "curl":
            let sending = ["-d", "--data", "-F", "--form", "-T", "--upload-file", "--json"]
            let method = all.firstIndex(where: { $0 == "-X" || $0 == "--request" }).flatMap { all.indices.contains($0 + 1) ? all[$0 + 1].uppercased() : nil }
            if all.contains(where: { word in sending.contains { word == $0 || word.hasPrefix($0 + "=") || word.hasPrefix("--data-") } }) || (method.map { $0 != "GET" && $0 != "HEAD" } ?? false) {
                stage.effects.insert(.externalMutation)
                stage.reasons.append("sends data")
            }
            if all.contains(where: { ["-o", "--output", "-O", "--remote-name", "--remote-name-all", "-J"].contains($0) || $0.hasPrefix("--output=") }) {
                stage.effects.insert(.localMutation)
                stage.reasons.append("saves the download to a file")
            }
        case "wget":
            let toStdout = zip(all, all.dropFirst()).contains { $0 == "-O" && $1 == "-" } || all.contains("-O-")
            if !toStdout {
                stage.effects.insert(.localMutation)
                stage.reasons.append("saves the download to a file")
            }
            if all.contains(where: { $0.hasPrefix("--post") || $0.hasPrefix("--method") }) {
                stage.effects.insert(.externalMutation)
                stage.reasons.append("sends data")
            }
        case "scp", "rsync", "sftp", "ssh", "ftp":
            stage.effects.formUnion([.externalMutation, .localMutation])
            stage.reasons.append(name == "ssh" ? "runs commands on another computer" : "copies files to or from another computer")
        default:
            break
        }
        return stage
    }

    private static func gitRiskRule(_ words: Arguments, paths: [String]) -> Stage {
        let all = words.all
        let subcommand = GitWords.subcommand(all) ?? ""
        let rest = GitWords.after(subcommand, in: all)
        let hosts = words.hosts(for: "git")
        switch subcommand {
        case "clone", "fetch", "pull", "ls-remote", "submodule":
            return Stage(level: .risky, effects: [.externalRetrieval, .localMutation], paths: paths, hosts: hosts, reasons: ["downloads from a remote repository" + (hosts.isEmpty ? "" : " (\(hosts.joined(separator: ", ")))")])
        case "push":
            let force = rest.contains { $0 == "-f" || $0.hasPrefix("--force") || $0.hasPrefix("+") }
            var stage = Stage(level: .risky, effects: [.externalMutation], paths: paths, hosts: hosts, reasons: ["pushes commits to a remote repository"])
            if force {
                stage.effects.insert(.destructive)
                stage.reasons.append("overwrites the remote history (force push)")
            }
            return stage
        case "reset" where rest.contains("--hard"), "clean", "restore":
            return Stage(level: .risky, effects: [.destructive, .localMutation], paths: paths, reasons: ["discards uncommitted changes"])
        case "checkout" where rest.contains("--") || rest.contains(".") || rest.contains("-f") || rest.contains("--force"):
            return Stage(level: .risky, effects: [.destructive, .localMutation], paths: paths, reasons: ["discards uncommitted changes"])
        case "rebase", "filter-branch", "filter-repo", "replace":
            return Stage(level: .risky, effects: [.destructive, .localMutation], paths: paths, reasons: ["rewrites Git history"])
        case "commit" where rest.contains("--amend"):
            return Stage(level: .risky, effects: [.destructive, .localMutation], paths: paths, reasons: ["rewrites the last commit"])
        case "branch" where rest.contains("-D") || rest.contains("-d") || rest.contains("--delete"),
             "stash" where rest.first == "drop" || rest.first == "clear",
             "tag" where rest.contains("-d") || rest.contains("--delete"):
            return Stage(level: .risky, effects: [.destructive, .localMutation], paths: paths, reasons: ["deletes Git data (\(subcommand))"])
        default:
            return Stage(level: .risky, effects: .localMutation, paths: paths, reasons: ["changes the Git repository (git \(subcommand.isEmpty ? "with options" : subcommand))"])
        }
    }

    // MARK: Shell builtins

    /// Builtins `/bin/sh` runs itself. `cd` moves the folder later paths resolve against.
    private static func shellBuiltin(_ name: String, arguments: [String], directory: inout String) -> Stage? {
        switch name {
        case "cd":
            let target = CanonicalPath.resolved(arguments.first ?? "~", relativeTo: directory)
            directory = target
            return Stage(level: .readOnly, effects: .localRead, paths: [target])
        case "echo", "printf", "test", "[", "true", "false", "pwd", ":", "exit", "wait", "type":
            return Stage(level: .readOnly, effects: .localRead)
        case "export", "unset", "set", "alias", "unalias", "readonly", "local", "shift", "umask", "ulimit", "trap", "hash":
            return Stage(level: .risky, unknown: true, reasons: ["changes shell settings (\(name))"])
        case "source", ".", "eval", "exec", "command", "builtin", "time", "nohup":
            return Stage(level: .risky, unknown: true, reasons: ["runs other code (\(name)); what it does cannot be checked in advance"])
        default:
            return nil
        }
    }

    /// Redirection targets that are not files.
    private static let harmlessTargets: Set<String> = ["/dev/null", "/dev/stdout", "/dev/stderr", "&1", "&2", "&-"]

    /// The folder a wildcard word reads: everything before the first wildcard ("Sources/*.swift" → "Sources").
    static func globFolder(_ word: String) -> String {
        guard let first = word.firstIndex(where: { "*?[{".contains($0) }) else { return word }
        let prefix = String(word[..<first])
        guard let slash = prefix.lastIndex(of: "/") else { return "." }
        let folder = String(prefix[...slash])
        return folder == "/" ? "/" : String(folder.dropLast())
    }

    private static func listed(_ items: [String]) -> String {
        guard !items.isEmpty else { return "the named items" }
        let shown = items.prefix(3).joined(separator: ", ")
        return items.count > 3 ? "\(shown) and \(items.count - 3) more" : shown
    }

    private static func unique(_ items: [String]) -> [String] {
        var seen = Set<String>()
        return items.filter { seen.insert($0).inserted }
    }
}

/// A command's arguments split into flags and positional words (`--` ends the flags).
struct Arguments {
    let all: [String]
    let flags: [String]
    let positional: [String]

    init(_ arguments: [String]) {
        all = arguments
        var flags: [String] = []
        var positional: [String] = []
        var ended = false
        for argument in arguments {
            if !ended, argument == "--" { ended = true; continue }
            if !ended, argument.hasPrefix("-"), argument != "-" { flags.append(argument) } else { positional.append(argument) }
        }
        self.flags = flags
        self.positional = positional
    }

    /// Words that name files or folders: anything with a slash or a leading `~` or `.`, the value of `--opt=value`
    /// when it looks like one, and plain words that exist in the folder. Search patterns that are not paths
    /// ("TODO") are left out; one that looks like a path is kept, which only makes a prompt more likely.
    func pathCandidates(in directory: String) -> [String] {
        var words = positional
        words += flags.compactMap { flag in flag.hasPrefix("--") ? flag.split(separator: "=", maxSplits: 1).dropFirst().first.map(String.init) : nil }
        return words.compactMap { word in
            guard !word.isEmpty, !Self.isURL(word), !word.contains("=") || word.hasPrefix("/") else { return nil }
            let looksLikePath = word.contains("/") || word.hasPrefix("~") || word.hasPrefix(".")
            let resolved = CanonicalPath.resolved(word, relativeTo: directory)
            return looksLikePath || FileManager.default.fileExists(atPath: resolved) ? resolved : nil
        }
    }

    /// Hosts a network program contacts: URL hosts, `user@host:path` and `host:path` for copy tools, and the first
    /// host-like word for ssh, ping and the lookup tools.
    func hosts(for program: String) -> [String] {
        var hosts: [String] = []
        for word in positional {
            if Self.isURL(word), let host = URLComponents(string: word)?.host, !host.isEmpty {
                hosts.append(host.lowercased())
            } else if ["scp", "rsync", "sftp", "git"].contains(program), let colon = word.firstIndex(of: ":"), !word.hasPrefix("/"), !word.hasPrefix(".") {
                // `user@host:path` or `host.domain:path`; a refspec like `HEAD:main` is not a host.
                let host = word[..<colon].split(separator: "@").last.map(String.init) ?? ""
                if !host.isEmpty, !host.contains("/"), word[..<colon].contains("@") || host.contains(".") || host == "localhost" {
                    hosts.append(host.lowercased())
                }
            }
        }
        if hosts.isEmpty, ["ssh", "ping", "ping6", "traceroute", "dig", "nslookup", "host", "whois", "nc", "ncat", "telnet", "ftp", "sftp"].contains(program),
           let word = positional.first(where: { $0.contains(".") || $0.contains("@") || $0 == "localhost" })
        {
            hosts.append((word.split(separator: "@").last.map(String.init) ?? word).lowercased())
        }
        return hosts
    }

    static func isURL(_ word: String) -> Bool {
        guard let scheme = word.split(separator: ":", maxSplits: 1).first, word.contains("://") else { return false }
        return scheme.allSatisfy { $0.isLetter || $0 == "+" }
    }
}

/// Finds Git's subcommand past its global options (`-C dir`, `--git-dir=…`, `--no-pager`).
public enum GitWords {
    private static let optionsWithValue: Set<String> = ["-C", "--git-dir", "--work-tree", "--namespace"]

    /// The subcommand of Git's arguments (the words after `git`), skipping global options and their values.
    public static func subcommand(_ words: [String]) -> String? {
        var index = 0
        while index < words.count {
            let word = words[index]
            if optionsWithValue.contains(word) { index += 2; continue }
            if word.hasPrefix("-") {
                // `--version` and `--help` act as subcommands.
                if word == "--version" || word == "--help" { return "version" }
                index += 1
                continue
            }
            return word
        }
        return nil
    }

    static func after(_ subcommand: String, in words: [String]) -> [String] {
        guard let index = words.firstIndex(of: subcommand) else { return [] }
        return Array(words[(index + 1)...])
    }

    /// Configuration-triggered programs switched off through the environment (spec §15.4), for Git run as a
    /// command: the arguments stay as typed.
    static let configEnvironment: [String: String] = {
        let settings = [
            ("core.pager", "cat"), ("core.fsmonitor", "false"), ("core.hooksPath", "/dev/null"), ("diff.external", ""),
            ("credential.helper", ""), ("protocol.allow", "never"),
        ]
        var environment = ["GIT_TERMINAL_PROMPT": "0", "GIT_OPTIONAL_LOCKS": "0", "GIT_PAGER": "cat", "GIT_CONFIG_COUNT": String(settings.count)]
        for (index, (key, value)) in settings.enumerated() {
            environment["GIT_CONFIG_KEY_\(index)"] = key
            environment["GIT_CONFIG_VALUE_\(index)"] = value
        }
        return environment
    }()
}
