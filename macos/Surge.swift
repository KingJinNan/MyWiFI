import AppKit

enum SurgeMode: String, CaseIterable {
    case direct, proxy, rule

    var title: String {
        switch self {
        case .direct: "直接连接"
        case .proxy: "全局代理"
        case .rule: "规则判定"
        }
    }

    var description: String {
        switch self {
        case .direct: "Surge 将流量直接发到目标服务器。"
        case .proxy: "Surge 将流量交给当前的全局代理策略。"
        case .rule: "Surge 按当前配置的规则选择出站策略。"
        }
    }
}

enum SurgeFeature: String, CaseIterable {
    case systemProxy = "system-proxy"
    case enhancedMode = "enhanced-mode"

    var title: String {
        switch self {
        case .systemProxy: "系统代理"
        case .enhancedMode: "增强模式"
        }
    }
}

/// A change the user asked Surge to make before its state is read back.
enum SurgeChange: Equatable {
    case mode(SurgeMode)
    case feature(SurgeFeature, Bool)
}

struct SurgeClient {
    static let bundleIdentifier = "com.nssurge.surge-mac"
    static let stoppedMessage = "Surge 未启动，暂不可切换出站模式。"

    var run: ([String]) throws -> String = runSurgeCLI
    var runningPID: () -> pid_t? = {
        NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleIdentifier)
            .first { !$0.isTerminated }?.processIdentifier
    }

    func read() throws -> SurgeMode {
        guard runningPID() != nil else { throw WiFiError(Self.stoppedMessage) }
        let response = try run(["mode", "get"])
        guard let line = response.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("Mode:") }),
              let mode = SurgeMode(rawValue: line.dropFirst("Mode:".count).trimmingCharacters(in: .whitespaces)) else {
            throw WiFiError("无法识别 Surge 返回的模式。")
        }
        return mode
    }

    func set(_ mode: SurgeMode, for pid: pid_t) throws {
        guard runningPID() == pid else { throw WiFiError("Surge 已退出或重新启动，请刷新后再试。") }
        _ = try run(["mode", "set", mode.rawValue])
    }

    func setFeature(_ feature: SurgeFeature, _ enabled: Bool, for pid: pid_t) throws {
        guard runningPID() == pid else { throw WiFiError("Surge 已退出或重新启动，请刷新后再试。") }
        _ = try run(["feature", "set", feature.rawValue, enabled ? "on" : "off"])
    }

    func readFeatures() throws -> [SurgeFeature: Bool] {
        guard runningPID() != nil else { return [:] }
        let output = try run(["feature", "list"])
        var states: [SurgeFeature: Bool] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2,
                  let feature = SurgeFeature(rawValue: parts[0].trimmingCharacters(in: .whitespaces)) else { continue }
            switch parts[1].trimmingCharacters(in: .whitespaces).lowercased() {
            case "on": states[feature] = true
            case "off": states[feature] = false
            default: break
            }
        }
        return states
    }
}

private func runSurgeCLI(_ arguments: [String]) throws -> String {
    let files = FileManager.default
    let applications = [URL(fileURLWithPath: "/Applications", isDirectory: true),
                        files.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)]
    let candidates = applications.map { $0.appendingPathComponent("Surge.app/Contents/Applications/surge-cli") }
    guard let executable = candidates.first(where: { files.isExecutableFile(atPath: $0.path) }) else {
        throw WiFiError("找不到 Surge CLI。请确认已安装支持出站模式命令的 Surge Mac。")
    }

    guard let result = try runProcess(executable, arguments, timeout: 5) else {
        throw WiFiError("Surge 响应超时，请刷新后重试。")
    }
    guard result.status == 0 else {
        throw WiFiError("Surge 命令执行失败。请确认 Surge 正在运行且支持该操作。")
    }
    return result.output
}

private final class OutputBuffer: @unchecked Sendable {
    var data = Data()
}

/// Runs a command and returns its exit status and standard output, or nil after the timeout.
/// Output is drained while the command runs, so a full pipe buffer cannot stall it.
func runProcess(_ executable: URL, _ arguments: [String],
                timeout: TimeInterval) throws -> (status: Int32, output: String)? {
    let process = Process()
    let output = Pipe()
    let finished = DispatchSemaphore(value: 0)
    let drained = DispatchSemaphore(value: 0)
    let buffer = OutputBuffer()
    process.executableURL = executable
    process.arguments = arguments
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    process.terminationHandler = { _ in finished.signal() }
    try process.run()
    let reader = output.fileHandleForReading
    DispatchQueue.global(qos: .userInitiated).async {
        buffer.data = reader.readDataToEndOfFile()
        drained.signal()
    }
    guard finished.wait(timeout: .now() + timeout) == .success else {
        if process.isRunning { process.terminate() }
        return nil
    }
    // A child process could keep the pipe open after the command exits; don't wait on it forever.
    guard drained.wait(timeout: .now() + 1) == .success else { return nil }
    return (process.terminationStatus, String(decoding: buffer.data, as: UTF8.self))
}
