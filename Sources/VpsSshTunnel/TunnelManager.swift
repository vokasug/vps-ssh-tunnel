import Foundation
import AppKit

struct TunnelProcess {
    let pid: Int32
    let arguments: [String]

    var target: String {
        arguments.last ?? ""
    }

    func matches(settings: Settings) -> Bool {
        guard let dIndex = arguments.firstIndex(of: "-D"),
              arguments.indices.contains(dIndex + 1),
              arguments[dIndex + 1] == String(settings.localPort),
              let pIndex = arguments.firstIndex(of: "-p"),
              arguments.indices.contains(pIndex + 1),
              arguments[pIndex + 1] == String(settings.sshPort) else {
            return false
        }
        return target == settings.server
    }
}

enum TunnelManager {

    @discardableResult
    private static func runSync(_ launchPath: String, _ arguments: [String]) -> (Int32, String) {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: launchPath)
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            return (-1, error.localizedDescription)
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let output = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (process.terminationStatus, output)
    }

    private static func runAsync(_ launchPath: String, _ arguments: [String],
                                 completion: @escaping (Int32, String) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let result = runSync(launchPath, arguments)
            DispatchQueue.main.async { completion(result.0, result.1) }
        }
    }

    static func runningTunnels(localPort: Int) -> [TunnelProcess] {
        let (status, output) = runSync("/usr/bin/pgrep", ["-f", "ssh -D \(localPort)"])
        guard status == 0 else { return [] }
        return output.split(whereSeparator: { $0.isNewline }).compactMap { line in
            guard let pid = Int32(line) else { return nil }
            let (psStatus, command) = runSync("/bin/ps", ["-ww", "-p", "\(pid)", "-o", "command="])
            guard psStatus == 0 else { return nil }
            let arguments = command.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard let executable = arguments.first,
                  URL(fileURLWithPath: executable).lastPathComponent == "ssh",
                  let dIndex = arguments.firstIndex(of: "-D"),
                  arguments.indices.contains(dIndex + 1),
                  Int(arguments[dIndex + 1]) == localPort else {
                return nil
            }
            return TunnelProcess(pid: pid, arguments: arguments)
        }
    }

    static func isTunnelProcessRunning(localPort: Int) -> Bool {
        !runningTunnels(localPort: localPort).isEmpty
    }

    static func isPortListening(localPort: Int) -> Bool {
        let (status, output) = runSync("/usr/sbin/lsof", [
            "-nP", "-iTCP:\(localPort)", "-sTCP:LISTEN", "-t"
        ])
        if status == 0 && !output.isEmpty { return true }
        for host in ["127.0.0.1", "::1"] {
            let (ncStatus, _) = runSync("/usr/bin/nc", ["-z", "-G", "1", host, "\(localPort)"])
            if ncStatus == 0 { return true }
        }
        return false
    }

    static func check(localPort: Int, completion: @escaping (Bool, String) -> Void) {
        checkURL("https://example.com", localPort: localPort, completion: completion)
    }

    static func checkTelegram(localPort: Int, completion: @escaping (Bool, String) -> Void) {
        checkURL("https://api.telegram.org", localPort: localPort, completion: completion)
    }

    private static func checkURL(_ url: String, localPort: Int,
                                 completion: @escaping (Bool, String) -> Void) {
        runAsync("/usr/bin/curl", [
            "-4", "--socks5", "127.0.0.1:\(localPort)",
            "-sS", "-o", "/dev/null", "-w", "%{http_code}",
            "--max-time", "10", url
        ]) { status, output in
            let detail = output.components(separatedBy: .newlines).joined(separator: " ")
            completion(status == 0 && (100...599).contains(Int(output) ?? 0), detail)
        }
    }

    static func start(settings: Settings, completion: @escaping (Bool, String) -> Void) {
        runAsync("/usr/bin/ssh", [
            "-D", "\(settings.localPort)",
            "-N", "-f",
            "-p", "\(settings.sshPort)",
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=5",
            "-o", "ExitOnForwardFailure=yes",
            "-o", "TCPKeepAlive=no",
            "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=2",
            settings.server
        ]) { status, output in
            completion(status == 0, output)
        }
    }

    static func stop(localPort: Int, completion: @escaping () -> Void) {
        runAsync("/usr/bin/pkill", ["-f", "ssh -D \(localPort)"]) { _, _ in
            waitForStop(localPort: localPort, completion: completion)
        }
    }

    private static func waitForStop(localPort: Int, completion: @escaping () -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let deadline = Date().addingTimeInterval(2)
            while isTunnelProcessRunning(localPort: localPort) && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.1)
            }
            DispatchQueue.main.async { completion() }
        }
    }

    static func stopSync(localPort: Int) {
        _ = runSync("/usr/bin/pkill", ["-f", "ssh -D \(localPort)"])
    }

    static func isAppRunning(bundleId: String) -> Bool {
        NSWorkspace.shared.runningApplications.contains {
            $0.bundleIdentifier == bundleId
        }
    }

    static func isChromeRunning() -> Bool {
        isAppRunning(bundleId: "com.google.Chrome")
    }

    static func isYandexRunning() -> Bool {
        isAppRunning(bundleId: "ru.yandex.desktop.yandex-browser")
    }

    static func isBraveRunning() -> Bool {
        isAppRunning(bundleId: "com.brave.Browser")
    }

    static func quitApp(processName: String, bundleId: String, completion: @escaping () -> Void) {
        runAsync("/usr/bin/pkill", ["-x", processName]) { _, _ in
            DispatchQueue.global(qos: .userInitiated).async {
                var attempts = 0
                while attempts < 50, isAppRunning(bundleId: bundleId) {
                    Thread.sleep(forTimeInterval: 0.1)
                    attempts += 1
                }
                DispatchQueue.main.async { completion() }
            }
        }
    }

    static func quitChrome(completion: @escaping () -> Void) {
        quitApp(processName: "Google Chrome", bundleId: "com.google.Chrome", completion: completion)
    }

    static func quitYandex(completion: @escaping () -> Void) {
        quitApp(processName: "Yandex", bundleId: "ru.yandex.desktop.yandex-browser", completion: completion)
    }

    static func quitBrave(completion: @escaping () -> Void) {
        quitApp(processName: "Brave Browser", bundleId: "com.brave.Browser", completion: completion)
    }

    static func openTelegram() {
        let path = FileManager.default.fileExists(atPath: "/Applications/Telegram.app")
            ? "/Applications/Telegram.app"
            : "/Applications/Telegram Desktop.app"
        runAsync("/usr/bin/open", [path]) { _, _ in }
    }

    static func openChrome(localPort: Int) {
        runAsync("/usr/bin/open", [
            "-a", "Google Chrome",
            "--args", "--proxy-server=socks5://127.0.0.1:\(localPort)"
        ]) { _, _ in }
    }

    static func openYandex(localPort: Int) {
        runAsync("/usr/bin/open", [
            "-a", "Yandex",
            "--args", "--proxy-server=socks5://127.0.0.1:\(localPort)"
        ]) { _, _ in }
    }

    static func openBrave(localPort: Int) {
        runAsync("/usr/bin/open", [
            "-a", "Brave Browser",
            "--args", "--proxy-server=socks5://127.0.0.1:\(localPort)"
        ]) { _, _ in }
    }
}
