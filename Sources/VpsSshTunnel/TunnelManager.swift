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

struct TunnelCheckResult {
    let working: Bool
    let processRunning: Bool
    let portListening: Bool
    let curlExitCode: Int32
    let localPort: Int

    var failureDescription: String {
        guard !working else { return "туннель работает" }
        guard processRunning else {
            if portListening {
                return "туннель не запущен: локальный порт \(localPort) занят другим процессом"
            }
            return "туннель не запущен: локальный порт \(localPort) не принимает подключения"
        }

        let reason: String
        switch curlExitCode {
        case 5:
            reason = "локальный прокси не смог подключиться"
        case 6:
            reason = "не удалось определить адрес проверочного сервера"
        case 7:
            reason = "SSH-сеанс запущен, но локальный прокси не отвечает"
        case 28:
            reason = "проверка через туннель не завершилась за 10 секунд"
        case 35, 52, 56:
            reason = "соединение через туннель оборвалось"
        default:
            reason = curlExitCode == 0
                ? "сервер вернул некорректный HTTP-ответ"
                : "проверка через прокси не прошла (код curl \(curlExitCode))"
        }
        return "туннель не отвечает: \(reason)"
    }
}

struct TunnelStopResult {
    let wasRunning: Bool
    let stopped: Bool
    let portListening: Bool
}

struct AppLaunchResult {
    let success: Bool
    let errorMessage: String?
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

    static func check(localPort: Int, completion: @escaping (TunnelCheckResult) -> Void) {
        requestThroughProxy("https://example.com", localPort: localPort) { status, output in
            if proxyRequestSucceeded(status: status, output: output) {
                completion(TunnelCheckResult(
                    working: true,
                    processRunning: true,
                    portListening: true,
                    curlExitCode: status,
                    localPort: localPort
                ))
                return
            }

            DispatchQueue.global(qos: .userInitiated).async {
                let processRunning = isTunnelProcessRunning(localPort: localPort)
                let portListening = processRunning ? true : isPortListening(localPort: localPort)
                DispatchQueue.main.async {
                    completion(TunnelCheckResult(
                        working: false,
                        processRunning: processRunning,
                        portListening: portListening,
                        curlExitCode: status,
                        localPort: localPort
                    ))
                }
            }
        }
    }

    static func checkTelegram(localPort: Int,
                              completion: @escaping (_ available: Bool, _ failureReason: String) -> Void) {
        requestThroughProxy("https://api.telegram.org", localPort: localPort) { status, output in
            if proxyRequestSucceeded(status: status, output: output) {
                completion(true, "")
            } else {
                completion(false, proxyFailureReason(status))
            }
        }
    }

    private static func requestThroughProxy(_ url: String, localPort: Int,
                                            completion: @escaping (Int32, String) -> Void) {
        runAsync("/usr/bin/curl", [
            "-4", "--socks5", "127.0.0.1:\(localPort)",
            "-sS", "-o", "/dev/null", "-w", "%{http_code}",
            "--max-time", "10", url
        ]) { status, output in
            let detail = output.components(separatedBy: .newlines).joined(separator: " ")
            completion(status, detail)
        }
    }

    private static func proxyRequestSucceeded(status: Int32, output: String) -> Bool {
        guard status == 0 else { return false }
        let code = Int(output.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        return (100...599).contains(code)
    }

    private static func proxyFailureReason(_ status: Int32) -> String {
        if status == 0 { return "сервер вернул некорректный HTTP-ответ" }
        switch status {
        case 5:
            return "локальный прокси не смог подключиться"
        case 6:
            return "не удалось определить адрес сервера"
        case 7:
            return "локальный прокси не отвечает"
        case 28:
            return "запрос не завершился за 10 секунд"
        case 35, 52, 56:
            return "соединение через туннель оборвалось"
        default:
            return "проверка через прокси не прошла (код curl \(status))"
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

    static func describeStartFailure(_ output: String) -> String {
        let lower = output.lowercased()
        if lower.contains("permission denied") {
            return "SSH-сервер отклонил подключение: проверьте ключ и имя пользователя"
        }
        if lower.contains("host key verification failed")
            || lower.contains("remote host identification has changed") {
            return "SSH-сервер не прошёл проверку ключа"
        }
        if lower.contains("could not resolve hostname") {
            return "не удалось определить адрес SSH-сервера"
        }
        if lower.contains("connection timed out") || lower.contains("operation timed out") {
            return "SSH-сервер не ответил вовремя"
        }
        if lower.contains("connection refused") {
            return "SSH-сервер отклонил подключение"
        }
        if lower.contains("no route to host") || lower.contains("network is unreachable") {
            return "SSH-сервер недоступен по сети"
        }
        if lower.contains("address already in use") {
            return "локальный порт уже используется"
        }
        if lower.contains("connection closed") || lower.contains("connection reset") {
            return "SSH-сервер закрыл подключение"
        }

        let line = output.split(whereSeparator: { $0.isNewline })
            .map(String.init)
            .last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) ?? ""
        let compact = line.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !compact.isEmpty else { return "SSH-сервер не сообщил причину" }
        return "SSH-сервер вернул ошибку: \(String(compact.prefix(240)))"
    }

    static func stop(localPort: Int, completion: @escaping (TunnelStopResult) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let wasRunning = isTunnelProcessRunning(localPort: localPort)
            if wasRunning {
                _ = runSync("/usr/bin/pkill", ["-f", "ssh -D \(localPort)"])
                let deadline = Date().addingTimeInterval(2)
                while isTunnelProcessRunning(localPort: localPort) && Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.1)
                }
            }
            let processRunning = isTunnelProcessRunning(localPort: localPort)
            let stopped = !processRunning
            let portListening = stopped ? isPortListening(localPort: localPort) : true
            DispatchQueue.main.async {
                completion(TunnelStopResult(
                    wasRunning: wasRunning,
                    stopped: stopped,
                    portListening: portListening
                ))
            }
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

    static func quitApp(processName: String, bundleId: String,
                        completion: @escaping (Bool) -> Void) {
        runAsync("/usr/bin/pkill", ["-x", processName]) { _, _ in
            let deadline = Date().addingTimeInterval(5)
            func poll() {
                if !isAppRunning(bundleId: bundleId) {
                    completion(true)
                    return
                }
                if Date() >= deadline {
                    completion(false)
                    return
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    poll()
                }
            }
            poll()
        }
    }

    static func quitChrome(completion: @escaping (Bool) -> Void) {
        quitApp(processName: "Google Chrome", bundleId: "com.google.Chrome", completion: completion)
    }

    static func quitYandex(completion: @escaping (Bool) -> Void) {
        quitApp(processName: "Yandex", bundleId: "ru.yandex.desktop.yandex-browser", completion: completion)
    }

    static func quitBrave(completion: @escaping (Bool) -> Void) {
        quitApp(processName: "Brave Browser", bundleId: "com.brave.Browser", completion: completion)
    }

    static func openTelegram(completion: @escaping (AppLaunchResult) -> Void) {
        let standard = FileManager.default.fileExists(atPath: "/Applications/Telegram.app")
        let path = standard ? "/Applications/Telegram.app" : "/Applications/Telegram Desktop.app"
        guard FileManager.default.fileExists(atPath: path) else {
            completion(AppLaunchResult(success: false, errorMessage: "приложение Telegram не найдено"))
            return
        }
        runAsync("/usr/bin/open", [path]) { status, _ in
            guard status == 0 else {
                completion(AppLaunchResult(success: false, errorMessage: "не удалось открыть Telegram"))
                return
            }
            waitForRunningApp(
                bundleId: "com.tdesktop.Telegram",
                appName: "Telegram",
                requiredArgument: nil,
                missingArgumentMessage: "",
                completion: completion
            )
        }
    }

    static func openChrome(localPort: Int, completion: @escaping (AppLaunchResult) -> Void) {
        launchBrowser(appName: "Chrome", applicationName: "Google Chrome",
                      bundleId: "com.google.Chrome", localPort: localPort, completion: completion)
    }

    static func openYandex(localPort: Int, completion: @escaping (AppLaunchResult) -> Void) {
        launchBrowser(appName: "Yandex", applicationName: "Yandex",
                      bundleId: "ru.yandex.desktop.yandex-browser", localPort: localPort, completion: completion)
    }

    static func openBrave(localPort: Int, completion: @escaping (AppLaunchResult) -> Void) {
        launchBrowser(appName: "Brave", applicationName: "Brave Browser",
                      bundleId: "com.brave.Browser", localPort: localPort, completion: completion)
    }

    private static func launchBrowser(appName: String, applicationName: String,
                                      bundleId: String, localPort: Int,
                                      completion: @escaping (AppLaunchResult) -> Void) {
        let proxyArgument = "--proxy-server=socks5://127.0.0.1:\(localPort)"
        runAsync("/usr/bin/open", ["-a", applicationName, "--args", proxyArgument]) { status, _ in
            guard status == 0 else {
                completion(AppLaunchResult(success: false, errorMessage: "не удалось открыть \(appName)"))
                return
            }
            waitForRunningApp(
                bundleId: bundleId,
                appName: appName,
                requiredArgument: proxyArgument,
                missingArgumentMessage: "\(appName) запущен, но без прокси 127.0.0.1:\(localPort)",
                completion: completion
            )
        }
    }

    private static func waitForRunningApp(bundleId: String, appName: String,
                                          requiredArgument: String?,
                                          missingArgumentMessage: String,
                                          timeout: TimeInterval = 10,
                                          completion: @escaping (AppLaunchResult) -> Void) {
        let deadline = Date().addingTimeInterval(timeout)

        func poll() {
            let applications = NSWorkspace.shared.runningApplications.filter {
                $0.bundleIdentifier == bundleId && !$0.isTerminated
            }

            if let argument = requiredArgument {
                if applications.contains(where: {
                    $0.isFinishedLaunching && appHasArgument($0, argument)
                }) {
                    completion(AppLaunchResult(success: true, errorMessage: nil))
                    return
                }
            } else if applications.contains(where: { $0.isFinishedLaunching }) {
                completion(AppLaunchResult(success: true, errorMessage: nil))
                return
            }

            if Date() >= deadline {
                let message: String
                if !applications.isEmpty {
                    if let requiredArgument,
                       applications.contains(where: { appHasArgument($0, requiredArgument) }) {
                        message = "\(appName) не завершил запуск"
                    } else if requiredArgument == nil {
                        message = "\(appName) не завершил запуск"
                    } else {
                        message = missingArgumentMessage
                    }
                } else {
                    message = "\(appName) не появился после запуска"
                }
                completion(AppLaunchResult(success: false, errorMessage: message))
                return
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                poll()
            }
        }

        poll()
    }

    private static func appHasArgument(_ app: NSRunningApplication, _ argument: String) -> Bool {
        let (status, command) = runSync("/bin/ps", [
            "-ww", "-p", "\(app.processIdentifier)", "-o", "command="
        ])
        return status == 0 && command.contains(argument)
    }
}
