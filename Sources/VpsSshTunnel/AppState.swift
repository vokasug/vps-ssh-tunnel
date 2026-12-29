import Foundation
import AppKit

enum MonitorState {
    case disabled
    case waiting
    case active
    case paused
}

final class AppState: ObservableObject {
    @Published var server: String { didSet { if !loading { saveSettings() } } }
    @Published var localPort: String { didSet { if !loading { saveSettings() } } }
    @Published var sshPort: String { didSet { if !loading { saveSettings() } } }
    @Published var autoRestart: Bool {
        didSet {
            if loading || oldValue == autoRestart { return }
            saveSettings()
            if autoRestart {
                enableAutoRestart()
            } else {
                disableAutoRestart()
            }
        }
    }

    @Published private(set) var actionBusy = false
    @Published var tunnelUp: Bool?
    @Published var otRunning = false
    @Published private(set) var otBusy = false
    @Published private(set) var tunnelBusy = false
    @Published private(set) var monitorState: MonitorState = .disabled

    let log = LogStore()
    let sshHosts: [SshHost] = SshHost.loadFromSshConfig()
    private let store = SettingsStore()
    private var loading = true
    private var lastSaved: Settings?
    private var monitorTimer: Timer?
    private var monitorBusy = false
    private var monitorPolicy = MonitorPolicy()
    private var monitorSuspendedByScreenSleep = false
    private var monitorGeneration = 0
    private var autoRecoveryRetrying = false

    var settings: Settings {
        Settings(
            server: server,
            localPort: Int(localPort) ?? 1080,
            sshPort: Int(sshPort) ?? 22,
            autoRestart: autoRestart
        )
    }

    var blocksUserActions: Bool {
        actionBusy || otBusy || tunnelBusy
    }

    var monitorStatusText: String? {
        switch monitorState {
        case .disabled:
            return nil
        case .waiting:
            return "Ждёт запуска туннеля"
        case .active:
            return "Слежу за туннелем"
        case .paused:
            return "Приостановлено: экран выключен"
        }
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
        monitorState = s.autoRestart ? .waiting : .disabled

        log.log("Программа запущена")
        switch result {
        case .loaded:
            log.log("Конфиг загружен: \(s.server), порт \(s.localPort), SSH-порт \(s.sshPort)")
        case .createdDefault:
            log.log("Конфиг не найден, создан с настройками по умолчанию")
        case .corruptedDefault:
            log.log("Конфиг повреждён, сброшен на настройки по умолчанию")
        }

        OpencodeTelegramManager.shared.setProcessExitHandler { [weak self] message in
            self?.log.log(message)
            self?.refreshOtStatus()
        }

        checkTunnelAtStartup(settings: s)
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
            _ = self.stopMonitorTimer()
            self.log.log("Экран выключен. Мониторинг приостановлен")
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.monitorSuspendedByScreenSleep else { return }
            self.monitorSuspendedByScreenSleep = false
            guard self.autoRestart else {
                self.monitorState = .disabled
                self.log.log("Экран включён. Автовосстановление выключено")
                return
            }
            if self.startMonitorIfNeeded() {
                self.log.log("Экран включён. Мониторинг возобновлён")
                self.monitorTick()
            } else {
                self.monitorState = .waiting
                self.log.log("Экран включён. Мониторинг не возобновлён")
            }
        }
    }

    private func saveSettings() {
        let s = settings
        guard s != lastSaved else { return }
        lastSaved = s
        do {
            try store.save(s)
        } catch {
            log.log("ОШИБКА: не удалось сохранить конфиг: \(error.localizedDescription)")
        }
    }

    private func checkTunnelAtStartup(settings s: Settings) {
        actionBusy = true
        log.beginOperation("Проверка туннеля при запуске")
        TunnelManager.check(localPort: s.localPort) { [weak self] result in
            guard let self else { return }
            self.tunnelUp = result.working
            if result.working {
                self.log.step("Туннель работает")
                self.autoRecoveryRetrying = false
                self.monitorPolicy.reset()
                if self.autoRestart, self.startMonitorIfNeeded() {
                    self.log.step("Мониторинг запущен: проверка каждые 10 секунд")
                }
            } else {
                self.log.step(Self.sentence(result.failureDescription))
                if self.autoRestart {
                    self.log.step("Автовосстановление начнёт работать после запуска туннеля")
                }
            }
            self.actionBusy = false
        }
    }

    private func enableAutoRestart() {
        actionBusy = true
        invalidateMonitorCheck()
        monitorState = .waiting
        log.beginOperation("Вы включаете автовосстановление")
        log.step("Автовосстановление включено")
        let port = settings.localPort

        TunnelManager.check(localPort: port) { [weak self] result in
            guard let self else { return }
            guard self.autoRestart else {
                self.actionBusy = false
                return
            }
            self.tunnelUp = result.working
            if result.working {
                self.log.step("Туннель работает")
                self.autoRecoveryRetrying = false
                self.monitorPolicy.reset()
                if self.startMonitorIfNeeded() {
                    self.log.step("Мониторинг запущен: проверка каждые 10 секунд")
                }
            } else {
                self.monitorState = .waiting
                self.log.step(Self.sentence(result.failureDescription))
                self.log.step("Автовосстановление начнёт работать после запуска туннеля")
            }
            self.actionBusy = false
        }
    }

    private func disableAutoRestart() {
        log.beginOperation("Вы выключаете автовосстановление")
        log.step("Автовосстановление выключено")
        if stopMonitorTimer() {
            log.step("Мониторинг остановлен")
        }
    }

    @discardableResult
    private func startMonitorIfNeeded() -> Bool {
        guard autoRestart, !monitorSuspendedByScreenSleep, monitorTimer == nil else {
            return false
        }
        installMonitorTimer()
        monitorState = .active
        return true
    }

    private func installMonitorTimer() {
        monitorTimer?.invalidate()
        monitorTimer = nil
        monitorPolicy.reset()
        monitorBusy = false
        monitorTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            self?.monitorTick()
        }
    }

    private func restartMonitorTimerAfterAttempt() {
        guard autoRestart, monitorTimer != nil, !monitorSuspendedByScreenSleep else { return }
        installMonitorTimer()
        monitorState = .active
    }

    @discardableResult
    private func stopMonitorTimer() -> Bool {
        monitorGeneration &+= 1
        let wasActive = monitorTimer != nil
        monitorTimer?.invalidate()
        monitorTimer = nil
        monitorBusy = false
        monitorPolicy.reset()
        autoRecoveryRetrying = false
        if autoRestart {
            monitorState = monitorSuspendedByScreenSleep ? .paused : .waiting
        } else {
            monitorState = .disabled
        }
        return wasActive
    }

    private func invalidateMonitorCheck() {
        monitorGeneration &+= 1
    }

    private func canStartAction(_ actionName: String) -> Bool {
        guard !blocksUserActions else {
            let reason = tunnelBusy ? "автовосстановление ещё выполняется" : "другое действие ещё выполняется"
            log.log("Действие «\(actionName)» не выполнено: \(reason)")
            return false
        }
        return true
    }

    func startTapped() {
        guard canStartAction("Запуск туннеля") else { return }
        actionBusy = true
        invalidateMonitorCheck()
        log.beginOperation("Вы запускаете туннель")
        ensureTunnel(settings: settings) { [weak self] result in
            guard let self else { return }
            if !result.working {
                self.log.step("ОШИБКА: \(result.errorMessage ?? "не удалось запустить туннель")")
            }
            self.actionBusy = false
        }
    }

    func checkTapped() {
        guard canStartAction("Проверка туннеля") else { return }
        actionBusy = true
        invalidateMonitorCheck()
        log.beginOperation("Вы проверяете туннель")
        log.step("Проверяю туннель")
        TunnelManager.check(localPort: settings.localPort) { [weak self] result in
            guard let self else { return }
            self.tunnelUp = result.working
            if result.working {
                self.log.step("Туннель работает")
                self.autoRecoveryRetrying = false
                self.monitorPolicy.reset()
                if self.startMonitorIfNeeded() {
                    self.log.step("Мониторинг запущен: проверка каждые 10 секунд")
                }
            } else {
                self.log.step(Self.sentence(result.failureDescription))
            }
            self.actionBusy = false
        }
    }

    func stopTapped() {
        guard canStartAction("Остановка туннеля") else { return }
        actionBusy = true
        invalidateMonitorCheck()
        log.beginOperation("Вы останавливаете туннель")
        let port = settings.localPort

        guard TunnelManager.isTunnelProcessRunning(localPort: port) else {
            log.step("Туннель уже не запущен")
            tunnelUp = false
            finishMonitoringAfterManualStop()
            actionBusy = false
            return
        }

        log.step("Останавливаю SSH-сеанс")
        TunnelManager.stop(localPort: port) { [weak self] result in
            guard let self else { return }
            guard result.stopped else {
                self.log.step("ОШИБКА: не удалось остановить SSH-сеанс")
                self.actionBusy = false
                return
            }
            self.tunnelUp = false
            if result.portListening {
                self.log.step("SSH-сеанс остановлен, но порт \(port) всё ещё занят другим процессом")
            } else {
                self.log.step("Туннель остановлен")
            }
            self.finishMonitoringAfterManualStop()
            self.actionBusy = false
        }
    }

    private func finishMonitoringAfterManualStop() {
        if stopMonitorTimer() {
            log.step("Мониторинг остановлен")
            if autoRestart {
                log.step("Автовосстановление снова заработает после запуска туннеля")
            }
        }
    }

    func telegramTapped() {
        launchAppWithConfirmation(
            appName: "Telegram",
            bundleId: "com.tdesktop.Telegram",
            processName: "Telegram",
            requiresTelegram: true
        ) { [weak self] in
            self?.launchTelegram()
        }
    }

    func chromeTapped() {
        launchAppWithConfirmation(
            appName: "Chrome",
            bundleId: "com.google.Chrome",
            processName: "Google Chrome",
            requiresTelegram: false
        ) { [weak self] in
            self?.launchChrome()
        }
    }

    func braveTapped() {
        launchAppWithConfirmation(
            appName: "Brave",
            bundleId: "com.brave.Browser",
            processName: "Brave Browser",
            requiresTelegram: false
        ) { [weak self] in
            self?.launchBrave()
        }
    }

    func yandexTapped() {
        launchAppWithConfirmation(
            appName: "Yandex",
            bundleId: "ru.yandex.desktop.yandex-browser",
            processName: "Yandex",
            requiresTelegram: false
        ) { [weak self] in
            self?.launchYandex()
        }
    }

    private func launchAppWithConfirmation(
        appName: String,
        bundleId: String,
        processName: String,
        requiresTelegram: Bool,
        launch: @escaping () -> Void
    ) {
        guard canStartAction("Запуск \(appName)") else { return }
        actionBusy = true
        invalidateMonitorCheck()
        log.beginOperation("Вы запускаете \(appName)")

        if TunnelManager.isAppRunning(bundleId: bundleId) {
            log.step("\(appName) уже запущен. Запрашиваю разрешение на перезапуск")
            let alert = NSAlert()
            alert.messageText = "\(appName) уже запущен"
            alert.informativeText = requiresTelegram
                ? "Закрыть текущий \(appName) и запустить заново?"
                : "Закрыть текущий \(appName) и запустить заново через туннель?"
            alert.addButton(withTitle: "Да")
            alert.addButton(withTitle: "Нет")
            guard alert.runModal() == .alertFirstButtonReturn else {
                log.step("Вы отказались перезапускать \(appName). \(appName) оставлен открытым")
                actionBusy = false
                return
            }

            log.step("Вы подтвердили перезапуск")
            log.step("Закрываю \(appName)")
            TunnelManager.quitApp(processName: processName, bundleId: bundleId) { [weak self] closed in
                guard let self else { return }
                guard closed else {
                    self.log.step("ОШИБКА: \(appName) не закрылся. Перезапуск через туннель отменён")
                    self.actionBusy = false
                    return
                }
                self.log.step("\(appName) закрыт")
                launch()
            }
        } else {
            launch()
        }
    }

    private func launchChrome() {
        launchBrowser(named: "Chrome") { port, completion in
            TunnelManager.openChrome(localPort: port, completion: completion)
        }
    }

    private func launchBrave() {
        launchBrowser(named: "Brave") { port, completion in
            TunnelManager.openBrave(localPort: port, completion: completion)
        }
    }

    private func launchYandex() {
        launchBrowser(named: "Yandex") { port, completion in
            TunnelManager.openYandex(localPort: port, completion: completion)
        }
    }

    private func launchBrowser(
        named appName: String,
        open: @escaping (Int, @escaping (AppLaunchResult) -> Void) -> Void
    ) {
        launchWithTunnel(appName: appName) { [weak self] settings, done in
            guard let self else {
                done()
                return
            }
            let port = settings.localPort
            self.log.step("Запускаю \(appName) с прокси 127.0.0.1:\(port)")
            open(port) { [weak self] result in
                guard let self else {
                    done()
                    return
                }
                if result.success {
                    self.log.step("\(appName) запущен с прокси 127.0.0.1:\(port)")
                } else {
                    self.log.step("ОШИБКА: \(result.errorMessage ?? "не удалось запустить \(appName)")")
                }
                done()
            }
        }
    }

    private func launchTelegram() {
        launchWithTunnel(appName: "Telegram", requiresTelegram: true) { [weak self] _, done in
            guard let self else {
                done()
                return
            }
            self.log.step("Запускаю Telegram")
            TunnelManager.openTelegram { [weak self] result in
                guard let self else {
                    done()
                    return
                }
                if result.success {
                    self.log.step("Telegram запущен")
                } else {
                    self.log.step("ОШИБКА: \(result.errorMessage ?? "не удалось запустить Telegram")")
                }
                done()
            }
        }
    }

    private struct TunnelSetupResult {
        let working: Bool
        let errorMessage: String?
    }

    private func ensureTunnel(settings s: Settings,
                              completion: @escaping (TunnelSetupResult) -> Void) {
        log.step("Проверяю туннель")
        TunnelManager.check(localPort: s.localPort) { [weak self] check in
            guard let self else { return }
            if check.working {
                let tunnels = TunnelManager.runningTunnels(localPort: s.localPort)
                if let wrong = tunnels.first(where: { !$0.matches(settings: s) }) {
                    self.tunnelUp = false
                    self.log.step("Туннель работает через \(wrong.target). Переключаюсь на \(s.server)")
                    self.startTunnel(settings: s, logSteps: true) { setup in
                        guard setup.working else {
                            completion(setup)
                            return
                        }
                        self.completeTunnelSetupSuccess(completion: completion)
                    }
                } else {
                    self.completeTunnelSetupSuccess(completion: completion)
                }
                return
            }

            self.tunnelUp = false
            self.log.step(Self.sentence(check.failureDescription))
            self.startTunnel(settings: s, logSteps: true) { setup in
                guard setup.working else {
                    completion(setup)
                    return
                }
                self.completeTunnelSetupSuccess(completion: completion)
            }
        }
    }

    private func completeTunnelSetupSuccess(
        completion: @escaping (TunnelSetupResult) -> Void
    ) {
        tunnelUp = true
        autoRecoveryRetrying = false
        monitorPolicy.reset()
        log.step("Туннель работает")
        if startMonitorIfNeeded() {
            log.step("Мониторинг запущен: проверка каждые 10 секунд")
        }
        completion(TunnelSetupResult(working: true, errorMessage: nil))
    }

    private func startTunnel(settings s: Settings, logSteps: Bool,
                             completion: @escaping (TunnelSetupResult) -> Void) {
        if logSteps, TunnelManager.isTunnelProcessRunning(localPort: s.localPort) {
            log.step("Останавливаю существующий SSH-сеанс")
        }

        TunnelManager.stop(localPort: s.localPort) { [weak self] stopResult in
            guard let self else { return }
            guard stopResult.stopped else {
                completion(TunnelSetupResult(
                    working: false,
                    errorMessage: "не удалось остановить существующий SSH-сеанс"
                ))
                return
            }
            guard !stopResult.portListening else {
                completion(TunnelSetupResult(
                    working: false,
                    errorMessage: "порт \(s.localPort) занят другим процессом"
                ))
                return
            }

            if logSteps {
                self.log.step("Запускаю SSH-сеанс \(s.server):\(s.sshPort)")
            }
            TunnelManager.start(settings: s) { [weak self] started, output in
                guard let self else { return }
                guard started else {
                    let reason = TunnelManager.describeStartFailure(output)
                    completion(TunnelSetupResult(
                        working: false,
                        errorMessage: "SSH-сеанс не запущен: \(reason)"
                    ))
                    return
                }

                if logSteps {
                    self.log.step("SSH-сеанс запущен, проверяю туннель")
                }
                TunnelManager.check(localPort: s.localPort) { check in
                    completion(TunnelSetupResult(
                        working: check.working,
                        errorMessage: check.working ? nil : check.failureDescription
                    ))
                }
            }
        }
    }

    private func verifyTelegram(
        settings s: Settings,
        completion: @escaping (_ available: Bool, _ failureReason: String?) -> Void
    ) {
        log.step("Проверяю доступность Telegram через туннель")
        TunnelManager.checkTelegram(localPort: s.localPort) { [weak self] ok, reason in
            guard let self else { return }
            if ok {
                self.log.step("Telegram доступен через туннель")
                completion(true, nil)
            } else {
                completion(false, "Telegram недоступен через туннель (сервер \(s.server)): \(reason)")
            }
        }
    }

    private func launchWithTunnel(
        appName: String,
        requiresTelegram: Bool = false,
        launch: @escaping (_ settings: Settings, _ done: @escaping () -> Void) -> Void
    ) {
        let s = settings
        ensureTunnel(settings: s) { [weak self] result in
            guard let self else { return }
            guard result.working else {
                let reason = result.errorMessage ?? "туннель не работает"
                self.log.step("ОШИБКА: \(reason). \(appName) не запущен")
                self.actionBusy = false
                return
            }

            let startApp = { [weak self] in
                guard let self else { return }
                launch(s) { [weak self] in
                    self?.actionBusy = false
                }
            }

            if requiresTelegram {
                self.verifyTelegram(settings: s) { [weak self] available, failure in
                    guard let self else { return }
                    guard available else {
                        self.log.step("ОШИБКА: \(failure ?? "Telegram недоступен через туннель"). \(appName) не запущен")
                        self.actionBusy = false
                        return
                    }
                    startApp()
                }
            } else {
                startApp()
            }
        }
    }

    private func monitorTick() {
        guard autoRestart, monitorTimer != nil, !monitorBusy, !blocksUserActions else { return }
        monitorBusy = true
        let s = settings
        let generation = monitorGeneration

        TunnelManager.check(localPort: s.localPort) { [weak self] result in
            guard let self else { return }
            guard self.monitorGeneration == generation else {
                self.monitorBusy = false
                return
            }
            guard self.autoRestart, self.monitorTimer != nil, !self.blocksUserActions else {
                self.monitorBusy = false
                return
            }

            if result.working {
                if self.monitorPolicy.consecutiveFailures > 0 || self.autoRecoveryRetrying {
                    self.log.log("Туннель снова отвечает")
                }
                self.autoRecoveryRetrying = false
                _ = self.monitorPolicy.restartNeeded(checkPassed: true, processRunning: true)
                self.tunnelUp = true
                self.monitorBusy = false
                return
            }

            self.tunnelUp = false
            let previousFailures = self.monitorPolicy.consecutiveFailures
            let restartNeeded = self.monitorPolicy.restartNeeded(
                checkPassed: false,
                processRunning: result.processRunning
            )
            guard restartNeeded else {
                if previousFailures == 0 {
                    self.log.log("\(Self.sentence(result.failureDescription)). Проверка 1 из 3 — продолжаю наблюдать")
                }
                self.monitorBusy = false
                return
            }

            self.beginAutoRecovery(
                result: result,
                previousFailures: previousFailures,
                generation: generation,
                settings: s
            )
        }
    }

    private func beginAutoRecovery(
        result: TunnelCheckResult,
        previousFailures: Int,
        generation: Int,
        settings s: Settings
    ) {
        let retrying = autoRecoveryRetrying
        if !retrying {
            let reason: String
            if result.processRunning, previousFailures > 0 {
                reason = "Три проверки подряд не прошли. \(Self.sentence(result.failureDescription))"
            } else {
                reason = Self.sentence(result.failureDescription)
            }
            log.beginOperation("Автовосстановление: перезапуск туннеля")
            log.step(reason)
        }

        tunnelBusy = true
        startTunnel(settings: s, logSteps: !retrying) { [weak self] setup in
            guard let self else { return }
            guard self.monitorGeneration == generation,
                  self.autoRestart,
                  self.monitorTimer != nil else {
                self.tunnelBusy = false
                self.monitorBusy = false
                return
            }

            if setup.working {
                self.tunnelUp = true
                if retrying {
                    self.log.log("Автовосстановление: туннель восстановлен")
                } else {
                    self.log.step("Туннель восстановлен")
                }
                self.autoRecoveryRetrying = false
            } else {
                self.tunnelUp = false
                let error = setup.errorMessage ?? "туннель не работает"
                if retrying {
                    self.log.log("ОШИБКА: автовосстановление: \(error). Повторю попытку автоматически")
                } else {
                    self.log.step("ОШИБКА: \(error). Повторю попытку автоматически")
                }
                self.autoRecoveryRetrying = true
            }

            self.tunnelBusy = false
            self.monitorBusy = false
            self.restartMonitorTimerAfterAttempt()
        }
    }

    func opencodeTelegramTapped() {
        guard canStartAction("Opencode Telegram") else { return }
        otBusy = true
        invalidateMonitorCheck()

        if otRunning {
            log.beginOperation("Вы останавливаете Opencode Telegram")
            OpencodeTelegramManager.shared.stop(
                log: { [weak self] line in
                    self?.log.step(line)
                },
                completion: { [weak self] in
                    guard let self else { return }
                    self.otRunning = false
                    self.log.step("Opencode Telegram остановлен")
                    self.otBusy = false
                }
            )
        } else {
            log.beginOperation("Вы запускаете Opencode Telegram")
            ensureTunnelForOpencodeTelegram()
        }
    }

    private func ensureTunnelForOpencodeTelegram() {
        let s = settings
        ensureTunnel(settings: s) { [weak self] result in
            guard let self else { return }
            guard result.working else {
                let error = result.errorMessage ?? "туннель не работает"
                self.log.step("ОШИБКА: \(error). Opencode Telegram не запущен")
                self.otBusy = false
                return
            }
            self.verifyTelegram(settings: s) { [weak self] available, failure in
                guard let self else { return }
                guard available else {
                    self.log.step("ОШИБКА: \(failure ?? "Telegram недоступен через туннель"). Opencode Telegram не запущен")
                    self.otBusy = false
                    return
                }
                self.startOtServices()
            }
        }
    }

    private func startOtServices() {
        OpencodeTelegramManager.shared.start(
            log: { [weak self] line in
                self?.log.step(line)
            },
            completion: { [weak self] ok, failure in
                guard let self else { return }
                self.otRunning = ok
                self.otBusy = false
                if ok {
                    self.log.step("Opencode Telegram работает")
                } else {
                    self.log.step("ОШИБКА: \(failure ?? "не удалось запустить Opencode Telegram"). Opencode Telegram не запущен")
                }
            }
        )
    }

    func refreshOtStatus() {
        OpencodeTelegramManager.shared.probeAsync { [weak self] status in
            guard let self else { return }
            if !self.otBusy {
                self.otRunning = status.running
            }
        }
    }

    func shutdown() {
        monitorTimer?.invalidate()
        monitorTimer = nil
        monitorBusy = false
        monitorPolicy.reset()
        OpencodeTelegramManager.shared.shutdownSync()
        let port = settings.localPort
        if TunnelManager.isTunnelProcessRunning(localPort: port) {
            TunnelManager.stopSync(localPort: port)
        }
    }

    private static func sentence(_ text: String) -> String {
        guard let first = text.first else { return text }
        return first.uppercased() + String(text.dropFirst())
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
