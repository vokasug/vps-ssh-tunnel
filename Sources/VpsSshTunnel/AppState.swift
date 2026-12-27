import Foundation
import AppKit

final class AppState: ObservableObject {
    @Published var server: String { didSet { if !loading { saveSettings() } } }
    @Published var localPort: String { didSet { if !loading { saveSettings() } } }
    @Published var sshPort: String { didSet { if !loading { saveSettings() } } }
    @Published var autoRestart: Bool {
        didSet {
            if loading { return }
            saveSettings()
            log.log(autoRestart ? "Автовосстановление включено" : "Автовосстановление выключено")
            updateMonitor()
        }
    }

    @Published private(set) var actionBusy = false
    @Published var tunnelUp: Bool?
    @Published var otRunning = false
    @Published private(set) var otBusy = false

    let log = LogStore()
    let sshHosts: [SshHost] = SshHost.loadFromSshConfig()
    private let store = SettingsStore()
    private var loading = true
    private var lastSaved: Settings?
    private var monitorTimer: Timer?
    private var monitorBusy = false
    private var monitorPolicy = MonitorPolicy()
    private var monitorSuspendedByScreenSleep = false

    var settings: Settings {
        Settings(
            server: server,
            localPort: Int(localPort) ?? 1080,
            sshPort: Int(sshPort) ?? 22,
            autoRestart: autoRestart
        )
    }

    init() {
        let result = store.load()
        let s: Settings
        switch result {
        case .loaded(let loaded):
            s = loaded
        case .createdDefault(let created):
            s = created
        case .corruptedDefault(let reset):
            s = reset
        }
        server = s.server
        localPort = String(s.localPort)
        sshPort = String(s.sshPort)
        autoRestart = s.autoRestart
        loading = false
        lastSaved = s

        log.log("Программа запущена")
        switch result {
        case .loaded:
            log.log("Конфиг загружен: \(s.server), порт \(s.localPort), ssh-порт \(s.sshPort)")
        case .createdDefault:
            log.log("Конфиг не найден, создан с настройками по умолчанию")
        case .corruptedDefault:
            log.log("Конфиг повреждён, сброшен на настройки по умолчанию")
        }
        if s.autoRestart {
            log.log("Проверка туннеля при запуске")
            TunnelManager.check(localPort: s.localPort) { [weak self] ok, output in
                guard let self else { return }
                self.tunnelUp = ok
                self.log.log(ok ? "Туннель работает" : "Туннель не работает\(output.isEmpty ? "" : ": \(output)")")
                if ok {
                    self.ensureMonitor()
                } else {
                    self.log.log("Туннель не работает, мониторинг не запущен")
                }
            }
        }

        refreshOtStatus()

        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.shutdown()
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.monitorTimer != nil else { return }
            self.monitorSuspendedByScreenSleep = true
            self.log.log("Экран выключен, автовосстановление приостановлено")
            self.stopMonitor()
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.monitorSuspendedByScreenSleep else { return }
            self.monitorSuspendedByScreenSleep = false
            self.log.log("Экран включён, автовосстановление возобновлено")
            self.ensureMonitor()
            self.monitorTick()
        }
    }

    private func saveSettings() {
        let s = settings
        guard s != lastSaved else { return }
        lastSaved = s
        do {
            try store.save(s)
            log.log("Конфиг сохранён")
        } catch {
            log.log("ОШИБКА: не удалось сохранить конфиг: \(error.localizedDescription)")
        }
    }

    func startTapped() {
        guard !actionBusy else {
            log.log("Старт уже выполняется, повторное нажатие проигнорировано")
            return
        }
        actionBusy = true
        log.log("Старт: проверка туннеля")
        ensureTunnel(settings: settings) { [weak self] result in
            guard let self else { return }
            if result.working && !result.started {
                self.log.log("Туннель уже работает")
            }
            self.actionBusy = false
        }
    }

    func checkTapped() {
        log.log("Проверка туннеля")
        TunnelManager.check(localPort: settings.localPort) { [weak self] ok, output in
            self?.tunnelUp = ok
            self?.log.log(ok ? "Туннель работает" : "Туннель не работает\(output.isEmpty ? "" : ": \(output)")")
        }
    }

    func stopTapped() {
        guard !actionBusy else {
            log.log("Другое действие ещё выполняется, Стоп проигнорирован")
            return
        }
        actionBusy = true
        let port = settings.localPort
        log.log("Стоп: проверка туннеля")
        TunnelManager.check(localPort: port) { [weak self] ok, _ in
            guard let self else { return }
            if !ok && !TunnelManager.isTunnelProcessRunning(localPort: port) {
                self.log.log("Туннель не запущен")
                self.actionBusy = false
                return
            }
            self.log.log("Остановка туннеля: pkill -f \"ssh -D \(port)\"")
            TunnelManager.stop(localPort: port) {
                self.tunnelUp = false
                self.log.log("Туннель остановлен")
                self.stopMonitor()
                self.actionBusy = false
            }
        }
    }

    func chromeTapped() {
        guard !actionBusy else {
            log.log("Другое действие ещё выполняется, запуск Chrome проигнорирован")
            return
        }
        actionBusy = true
        if TunnelManager.isChromeRunning() {
            log.log("Chrome уже запущен, запрос подтверждения")
            let alert = NSAlert()
            alert.messageText = "Chrome уже запущен"
            alert.informativeText = "Закрыть текущий Chrome и запустить заново через туннель?"
            alert.addButton(withTitle: "Да")
            alert.addButton(withTitle: "Нет")
            guard alert.runModal() == .alertFirstButtonReturn else {
                log.log("Запуск Chrome отменён пользователем")
                actionBusy = false
                return
            }
            log.log("Закрытие Chrome")
            TunnelManager.quitChrome { [weak self] in
                self?.launchChrome()
            }
        } else {
            launchChrome()
        }
    }

    func telegramTapped() {
        guard !actionBusy else {
            log.log("Другое действие ещё выполняется, запуск Telegram проигнорирован")
            return
        }
        actionBusy = true
        let bundleId = "com.tdesktop.Telegram"
        if TunnelManager.isAppRunning(bundleId: bundleId) {
            log.log("Telegram уже запущен, запрос подтверждения")
            let alert = NSAlert()
            alert.messageText = "Telegram уже запущен"
            alert.informativeText = "Закрыть текущий Telegram и запустить заново?"
            alert.addButton(withTitle: "Да")
            alert.addButton(withTitle: "Нет")
            guard alert.runModal() == .alertFirstButtonReturn else {
                log.log("Запуск Telegram отменён пользователем")
                actionBusy = false
                return
            }
            log.log("Закрытие Telegram")
            TunnelManager.quitApp(processName: "Telegram", bundleId: bundleId) { [weak self] in
                self?.launchTelegram()
            }
        } else {
            launchTelegram()
        }
    }

    private func launchTelegram() {
        launchWithTunnel(appName: "Telegram", requiresTelegram: true) { _ in
            self.log.log("Запуск Telegram")
            TunnelManager.openTelegram()
        }
    }

    func yandexTapped() {
        guard !actionBusy else {
            log.log("Другое действие ещё выполняется, запуск Yandex проигнорирован")
            return
        }
        actionBusy = true
        if TunnelManager.isYandexRunning() {
            log.log("Yandex уже запущен, запрос подтверждения")
            let alert = NSAlert()
            alert.messageText = "Yandex уже запущен"
            alert.informativeText = "Закрыть текущий Yandex и запустить заново через туннель?"
            alert.addButton(withTitle: "Да")
            alert.addButton(withTitle: "Нет")
            guard alert.runModal() == .alertFirstButtonReturn else {
                log.log("Запуск Yandex отменён пользователем")
                actionBusy = false
                return
            }
            log.log("Закрытие Yandex")
            TunnelManager.quitYandex { [weak self] in
                self?.launchYandex()
            }
        } else {
            launchYandex()
        }
    }

    private func launchYandex() {
        launchWithTunnel(appName: "Yandex") { s in
            self.log.log("Запуск Yandex через socks5://127.0.0.1:\(s.localPort)")
            TunnelManager.openYandex(localPort: s.localPort)
        }
    }

    func braveTapped() {
        guard !actionBusy else {
            log.log("Другое действие ещё выполняется, запуск Brave проигнорирован")
            return
        }
        actionBusy = true
        if TunnelManager.isBraveRunning() {
            log.log("Brave уже запущен, запрос подтверждения")
            let alert = NSAlert()
            alert.messageText = "Brave уже запущен"
            alert.informativeText = "Закрыть текущий Brave и запустить заново через туннель?"
            alert.addButton(withTitle: "Да")
            alert.addButton(withTitle: "Нет")
            guard alert.runModal() == .alertFirstButtonReturn else {
                log.log("Запуск Brave отменён пользователем")
                actionBusy = false
                return
            }
            log.log("Закрытие Brave")
            TunnelManager.quitBrave { [weak self] in
                self?.launchBrave()
            }
        } else {
            launchBrave()
        }
    }

    private func launchBrave() {
        launchWithTunnel(appName: "Brave") { s in
            self.log.log("Запуск Brave через socks5://127.0.0.1:\(s.localPort)")
            TunnelManager.openBrave(localPort: s.localPort)
        }
    }

    private func launchChrome() {
        launchWithTunnel(appName: "Chrome") { s in
            self.log.log("Запуск Chrome через socks5://127.0.0.1:\(s.localPort)")
            TunnelManager.openChrome(localPort: s.localPort)
        }
    }

    private struct TunnelSetupResult {
        let working: Bool
        let started: Bool
        let detail: String
    }

    private func ensureTunnel(settings s: Settings,
                              completion: @escaping (TunnelSetupResult) -> Void) {
        TunnelManager.check(localPort: s.localPort) { [weak self] ok, output in
            guard let self else { return }
            if ok {
                let tunnels = TunnelManager.runningTunnels(localPort: s.localPort)
                if let wrong = tunnels.first(where: { !$0.matches(settings: s) }) {
                    self.tunnelUp = false
                    self.log.log("Туннель работает через \(wrong.target), переключаю на \(s.server)")
                    self.startTunnel(settings: s, completion: completion)
                } else {
                    self.tunnelUp = true
                    self.ensureMonitor()
                    completion(TunnelSetupResult(working: true, started: false, detail: output))
                }
                return
            }
            self.tunnelUp = false
            let detail = output.isEmpty ? "" : ": \(output)"
            self.log.log("Туннель не работает\(detail), запуск: ssh -D \(s.localPort) -p \(s.sshPort) \(s.server)")
            self.startTunnel(settings: s, completion: completion)
        }
    }

    private func startTunnel(settings s: Settings,
                             completion: @escaping (TunnelSetupResult) -> Void) {
        let existing = TunnelManager.runningTunnels(localPort: s.localPort)
        if !existing.isEmpty {
            let pids = existing.map { String($0.pid) }.joined(separator: ", ")
            log.log("Останавливаю существующий SSH-процесс (PID \(pids))")
        }
        TunnelManager.stop(localPort: s.localPort) { [weak self] in
            guard let self else { return }
            if TunnelManager.isPortListening(localPort: s.localPort) {
                let detail = "порт \(s.localPort) занят другим процессом"
                self.log.log("ОШИБКА: запуск туннеля не удался: \(detail)")
                completion(TunnelSetupResult(working: false, started: false, detail: detail))
                return
            }
            TunnelManager.start(settings: s) { [weak self] started, output in
                guard let self else { return }
                guard started else {
                    let detail = output.isEmpty ? "" : ": \(output)"
                    self.log.log("ОШИБКА: запуск туннеля не удался\(detail)")
                    completion(TunnelSetupResult(working: false, started: false, detail: output))
                    return
                }
                self.log.log("Команда запуска выполнена, проверка туннеля")
                TunnelManager.check(localPort: s.localPort) { [weak self] working, checkOutput in
                    guard let self else { return }
                    self.tunnelUp = working
                    let detail = checkOutput.isEmpty ? "" : ": \(checkOutput)"
                    self.log.log(working ? "Туннель работает" : "Туннель не работает\(detail)")
                    if working {
                        self.ensureMonitor()
                    }
                    completion(TunnelSetupResult(
                        working: working,
                        started: true,
                        detail: working ? "" : checkOutput
                    ))
                }
            }
        }
    }

    private func verifyTelegram(settings s: Settings, actionName: String,
                                completion: @escaping (Bool) -> Void) {
        log.log("Проверка доступности Telegram через туннель")
        TunnelManager.checkTelegram(localPort: s.localPort) { [weak self] ok, output in
            guard let self else { return }
            if ok {
                completion(true)
                return
            }
            let detail = output.isEmpty ? "" : ": \(output)"
            self.log.log("ОШИБКА: Telegram недоступен через туннель (сервер \(s.server))\(detail), \(actionName) не запущен")
            completion(false)
        }
    }

    private func launchWithTunnel(appName: String, requiresTelegram: Bool = false,
                                  launch: @escaping (Settings) -> Void) {
        let s = settings
        log.log("Проверка туннеля перед запуском \(appName)")
        ensureTunnel(settings: s) { [weak self] result in
            guard let self else { return }
            guard result.working else {
                let detail = result.detail.isEmpty ? "" : ": \(result.detail)"
                self.log.log("ОШИБКА: туннель не работает\(detail), \(appName) не запущен")
                self.actionBusy = false
                return
            }
            let launchApp = { [weak self] in
                guard let self else { return }
                launch(s)
                self.actionBusy = false
            }
            if requiresTelegram {
                self.verifyTelegram(settings: s, actionName: appName) { ok in
                    if ok {
                        launchApp()
                    } else {
                        self.actionBusy = false
                    }
                }
            } else {
                launchApp()
            }
        }
    }

    private func ensureMonitor() {
        guard autoRestart, monitorTimer == nil else { return }
        log.log("Автовосстановление включено, мониторинг запущен")
        updateMonitor()
    }

    private func stopMonitor() {
        monitorPolicy.reset()
        guard monitorTimer != nil else { return }
        monitorTimer?.invalidate()
        monitorTimer = nil
        monitorBusy = false
        log.log("Мониторинг остановлен")
    }

    private func updateMonitor() {
        monitorTimer?.invalidate()
        monitorTimer = nil
        monitorPolicy.reset()
        guard autoRestart else { return }
        monitorTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            self?.monitorTick()
        }
    }

    private func monitorTick() {
        guard !monitorBusy else { return }
        monitorBusy = true
        let s = settings
        TunnelManager.check(localPort: s.localPort) { [weak self] ok, output in
            guard let self else { return }
            if ok {
                _ = self.monitorPolicy.restartNeeded(checkPassed: true, processRunning: true)
                self.tunnelUp = true
                self.monitorBusy = false
                return
            }
            self.tunnelUp = false
            let processRunning = TunnelManager.isTunnelProcessRunning(localPort: s.localPort)
            let restartNeeded = self.monitorPolicy.restartNeeded(checkPassed: false, processRunning: processRunning)
            let detail = output.isEmpty ? "" : ": \(output)"
            guard restartNeeded else {
                self.log.log("Автовосстановление: проверка не прошла (\(self.monitorPolicy.consecutiveFailures)/3), перезапуск отложен\(detail)")
                self.monitorBusy = false
                return
            }
            self.log.log(processRunning
                ? "Автовосстановление: 3 проверки подряд не прошли, перезапуск\(detail)"
                : "Автовосстановление: SSH-процесс не запущен, перезапуск\(detail)")
            TunnelManager.stop(localPort: s.localPort) {
                TunnelManager.start(settings: s) { started, output in
                    guard self.autoRestart, self.monitorTimer != nil else {
                        TunnelManager.stop(localPort: s.localPort) {
                            self.monitorBusy = false
                        }
                        return
                    }
                    guard started else {
                        self.log.log("ОШИБКА: автовосстановление: запуск не удался\(output.isEmpty ? "" : ": \(output)")")
                        self.failMonitor()
                        return
                    }
                    TunnelManager.check(localPort: s.localPort) { ok2, output2 in
                        guard self.monitorTimer != nil else {
                            TunnelManager.stop(localPort: s.localPort) {
                                self.monitorBusy = false
                            }
                            return
                        }
                        if ok2 {
                            self.tunnelUp = true
                            self.log.log("Автовосстановление: туннель восстановлен")
                            self.monitorBusy = false
                            self.updateMonitor()
                        } else {
                            self.log.log("ОШИБКА: автовосстановление: туннель не работает после перезапуска\(output2.isEmpty ? "" : ": \(output2)")")
                            self.failMonitor()
                        }
                    }
                }
            }
        }
    }

    private func failMonitor() {
        log.log("Автовосстановление: попытка не удалась, повтор через 10 с")
        monitorBusy = false
        updateMonitor()
    }

    func opencodeTelegramTapped() {
        guard !otBusy else {
            log.log("Opencode Telegram: действие уже выполняется, нажатие проигнорировано")
            return
        }
        otBusy = true
        if otRunning {
            log.log("Opencode Telegram: остановка")
            OpencodeTelegramManager.shared.stop(log: { [weak self] line in
                self?.log.log(line)
            }) { [weak self] in
                guard let self else { return }
                self.otRunning = false
                self.otBusy = false
                self.log.log("Opencode Telegram: остановлен")
            }
        } else {
            ensureTunnelForOpencodeTelegram()
        }
    }

    private func ensureTunnelForOpencodeTelegram() {
        let s = settings
        log.log("Opencode Telegram: проверка туннеля")
        ensureTunnel(settings: s) { [weak self] result in
            guard let self else { return }
            guard result.working else {
                let detail = result.detail.isEmpty ? "" : ": \(result.detail)"
                self.log.log("ОШИБКА: туннель не работает\(detail), Opencode Telegram не запущен")
                self.otBusy = false
                return
            }
            self.verifyTelegram(settings: s, actionName: "Opencode Telegram") { ok in
                if ok {
                    self.startOtServices()
                } else {
                    self.otBusy = false
                }
            }
        }
    }

    private func startOtServices() {
        OpencodeTelegramManager.shared.start(log: { [weak self] line in
            self?.log.log(line)
        }) { [weak self] ok in
            guard let self else { return }
            self.otRunning = ok
            self.otBusy = false
            self.log.log(ok ? "Opencode Telegram: работает" : "ОШИБКА: Opencode Telegram не запущен")
        }
    }

    func refreshOtStatus() {
        OpencodeTelegramManager.shared.probeAsync { [weak self] status in
            self?.otRunning = status.running
        }
    }

    func shutdown() {
        monitorTimer?.invalidate()
        OpencodeTelegramManager.shared.shutdownSync()
        let port = settings.localPort
        if TunnelManager.isTunnelProcessRunning(localPort: port) {
            TunnelManager.stopSync(localPort: port)
        }
    }
}

struct SshHost: Identifiable, Hashable {
    let alias: String
    let ip: String
    var id: String { alias }

    static func loadFromSshConfig() -> [SshHost] {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".ssh/config")
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        var hosts: [SshHost] = []
        var aliases: [String] = []
        var hostName: String?
        func flush() {
            defer { aliases = []; hostName = nil }
            guard let ip = hostName else { return }
            for alias in aliases {
                hosts.append(SshHost(alias: alias, ip: ip))
            }
        }
        for rawLine in content.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "=" })
            guard let key = parts.first?.lowercased() else { continue }
            if key == "host" {
                flush()
                aliases = parts.dropFirst().map(String.init).filter {
                    !$0.contains("*") && !$0.contains("?") && !$0.hasPrefix("!")
                }
            } else if key == "hostname", parts.count > 1 {
                hostName = String(parts[1])
            }
        }
        flush()
        return hosts.sorted { $0.alias.localizedCaseInsensitiveCompare($1.alias) == .orderedAscending }
    }
}
