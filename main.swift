import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: — Модели

struct ProxyConfig: Identifiable, Codable, Hashable {
    var id = UUID()
    var name: String = ""
    var scheme: String = "socks5"      // socks5 | http
    var host: String = ""
    var port: Int = 1080
    var user: String = ""
    var pass: String = ""
    var lastTest: String = ""          // результат проверки: "1.2.3.4 · 230 мс"
    var alive: Bool?
    var country: String = ""           // код страны выходного IP, например US

    var upstreamURL: String {
        let auth = user.isEmpty ? "" : "\(user):\(pass)@"
        return "\(scheme)://\(auth)\(host):\(port)"
    }
    var display: String { "\(host):\(port)" }
}

struct ProgramConfig: Identifiable, Codable, Hashable {
    var id = UUID()
    var name: String = ""
    var localPort: Int = 8848
    var proxyId: UUID?
    var appPath: String = ""
    var launchArgs: String = "--proxy-server=http://127.0.0.1:{port}"
    var autoFailover: Bool = true      // при падении прокси автоматически переключить на другой рабочий
    var routeMode: String = "all"      // all — весь трафик через прокси | domains — только сайты из списка
    var domains: [String] = []         // сайты для режима domains
    var separateProfile: Bool = true   // отдельный профиль (нужно Chrome/Electron, чтобы применился прокси)
    var noProxyEnv: Bool = false       // запустить БЕЗ прокси-переменных (приложению прокси не нужен)
    var running: Bool = false          // рантайм-статус, не сохраняется осмысленно

    static let defaultArgs = "--proxy-server=http://127.0.0.1:{port}"

    // пользовательский декодер — чтобы старые конфиги без routeMode/domains читались
    init(id: UUID = UUID(), name: String = "", localPort: Int = 8848, proxyId: UUID? = nil,
         appPath: String = "", launchArgs: String = ProgramConfig.defaultArgs,
         autoFailover: Bool = true, routeMode: String = "all", domains: [String] = [],
         separateProfile: Bool = true, noProxyEnv: Bool = false, running: Bool = false) {
        self.id = id
        self.name = name
        self.localPort = localPort
        self.proxyId = proxyId
        self.appPath = appPath
        self.launchArgs = launchArgs
        self.autoFailover = autoFailover
        self.routeMode = routeMode
        self.domains = domains
        self.separateProfile = separateProfile
        self.noProxyEnv = noProxyEnv
        self.running = running
    }

    enum CodingKeys: String, CodingKey {
        case id, name, localPort, proxyId, appPath, launchArgs, autoFailover, routeMode, domains, separateProfile, noProxyEnv
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        localPort = try c.decodeIfPresent(Int.self, forKey: .localPort) ?? 8848
        proxyId = try c.decodeIfPresent(UUID.self, forKey: .proxyId)
        appPath = try c.decodeIfPresent(String.self, forKey: .appPath) ?? ""
        launchArgs = try c.decodeIfPresent(String.self, forKey: .launchArgs) ?? ProgramConfig.defaultArgs
        autoFailover = try c.decodeIfPresent(Bool.self, forKey: .autoFailover) ?? true
        routeMode = try c.decodeIfPresent(String.self, forKey: .routeMode) ?? "all"
        domains = try c.decodeIfPresent([String].self, forKey: .domains) ?? []
        separateProfile = try c.decodeIfPresent(Bool.self, forKey: .separateProfile) ?? true
        noProxyEnv = try c.decodeIfPresent(Bool.self, forKey: .noProxyEnv) ?? false
        running = false
    }
}

struct AppSettings: Codable, Equatable {
    var healthIntervalSec: Int = 60     // как часто проверять прокси
    var failThreshold: Int = 2          // неудачных проверок подряд до переключения
    var autoRestartGost: Bool = true    // ретраи: перезапускать мост при падении
    var gostMaxRetries: Int = 3         // максимум ретраев моста
}

struct AppConfig: Codable {
    var proxies: [ProxyConfig] = []
    var programs: [ProgramConfig] = []
    var settings: AppSettings? = nil    // optional — совместимость со старыми конфигами
}

extension Notification.Name {
    static let bridgeStateChanged = Notification.Name("BridgeStateChanged")
}

// MARK: — Менеджер мостов

final class BridgeManager: ObservableObject {
    static let shared = BridgeManager()

    @Published var proxies: [ProxyConfig] = []
    @Published var programs: [ProgramConfig] = []
    @Published var logText: String = ""

    let configURL: URL
    private var procs: [UUID: Process] = [:]
    private let procsLock = NSLock()
    private func procsGet(_ id: UUID) -> Process? { procsLock.lock(); defer { procsLock.unlock() }; return procs[id] }
    private func procsContains(_ id: UUID) -> Bool { procsLock.lock(); defer { procsLock.unlock() }; return procs[id] != nil }
    private func procsSet(_ id: UUID, _ p: Process?) { procsLock.lock(); defer { procsLock.unlock() }; procs[id] = p }
    private var healthTimer: Timer?
    private var failCounts: [UUID: Int] = [:]
    private var aliveState: [UUID: Bool] = [:]
    private var isChecking = false
    private var desired: [UUID: Bool] = [:]   // мост должен работать (включён пользователем)
    private var gostRetries: [UUID: Int] = [:]
    private var lastFailoverFor: [UUID: UUID] = [:] // программа → прокси, с которого уже переключались
    private var lastFailoverAt: [UUID: Date] = [:]  // защита от пинг-понга прокси
    private var initDone = false              // уведомления не шлём, пока синглтон не доинициализирован
    private let workQueue = DispatchQueue(label: "bridge.work", qos: .userInitiated) // блокирующая работа не на UI-потоке
    private var wasRunningAtLoad: Set<UUID> = [] // мосты, включённые до перезапуска приложения
    var settings = AppSettings()

    var gostPath: String {
        let p = NSString(string: "~/.local/bin/gost").expandingTildeInPath
        return FileManager.default.fileExists(atPath: p) ? p : "/usr/local/bin/gost"
    }

    private init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ProxyBridge", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        configURL = dir.appendingPathComponent("config.json")

        if let data = try? Data(contentsOf: configURL),
           let cfg = try? JSONDecoder().decode(AppConfig.self, from: data) {
            proxies = cfg.proxies
            programs = cfg.programs
            if let s = cfg.settings { settings = s }
            for i in programs.indices where programs[i].running {
                wasRunningAtLoad.insert(programs[i].id)
                programs[i].running = false
            }
        } else {
            importLegacy()
        }
        appendLog("AIVA Proxy Bridge запущен. Мосты продолжают работать, даже если закрыть окно.")
        appendLog("Автопроверка прокси каждые \(settings.healthIntervalSec) сек; упавший прокси у программ с авто-переключением заменяется на другой рабочий. Ретраи моста: \(settings.autoRestartGost ? "до \(settings.gostMaxRetries)" : "выключены").")
        startHealthMonitor()
        adoptRunningGosts()
        // мосты, включённые до перезапуска приложения, поднимаем заново (если gost не выжил)
        for prog in programs where wasRunningAtLoad.contains(prog.id)
            && !adoptedIds.contains(prog.id) && !procsContains(prog.id) {
            appendLog("↻ «\(prog.name)»: мост был включён — поднимаю после перезапуска приложения.")
            startBridge(prog)
        }
        initDone = true
    }

    // MARK: подбор мостов от прошлых запусков (gost живут дольше приложения)

    private var adoptedIds: Set<UUID> = []

    private func adoptRunningGosts() {
        for i in programs.indices {
            let port = programs[i].localPort
            guard let pid = Self.pidListening(port) else { continue }
            let cmd = Self.commandLine(pid)
            guard cmd.lowercased().contains("gost") else {
                appendLog("⚠️ Порт \(port) занят чужим процессом (pid \(pid)), не gost — мост «\(programs[i].name)» не запустить, освободи порт.")
                continue
            }
            adoptedIds.insert(programs[i].id)
            desired[programs[i].id] = true
            markRunning(programs[i].id, true)
            // синхронизируем выбранный прокси с реально запущенным gost (флаг -F ...)
            if let range = cmd.range(of: "-F "),
               let url = cmd[range.upperBound...].split(separator: " ").first,
               let comps = URLComponents(string: String(url)), let host = comps.host {
                if let j = proxies.firstIndex(where: { $0.host == host && $0.port == (comps.port ?? 1080) }) {
                    programs[i].proxyId = proxies[j].id
                }
            }
            appendLog("Принят работающий мост «\(programs[i].name)»: 127.0.0.1:\(port) (запущен раньше, gost pid \(pid))")
        }
        if !adoptedIds.isEmpty { save() }
    }

    static func pidListening(_ port: Int) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        p.arguments = ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-t"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        try? p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let s = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return s.split(separator: "\n").first.map(String.init)
    }

    static func commandLine(_ pid: String) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-p", pid, "-o", "command="]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        try? p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    // MARK: настройки

    func updateSettings(_ s: AppSettings) {
        settings = s
        save()
        scheduleHealthTimer()
        appendLog("⚙️ Настройки: проверка каждые \(s.healthIntervalSec) сек · переключение после \(s.failThreshold) неудач · ретраи моста \(s.autoRestartGost ? "до \(s.gostMaxRetries)" : "выключены")")
    }

    // MARK: автопроверка и failover

    func startHealthMonitor() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.checkAll() }
        scheduleHealthTimer()
    }

    private func scheduleHealthTimer() {
        healthTimer?.invalidate()
        healthTimer = Timer.scheduledTimer(withTimeInterval: TimeInterval(settings.healthIntervalSec), repeats: true) { [weak self] _ in
            self?.checkAll()
        }
    }

    func checkAll() {
        guard !isChecking else { return }
        isChecking = true
        for p in proxies { testProxy(p) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in self?.isChecking = false }
    }

    /// Итог проверки: счётчики подряд идущих неудач и решение о переключении
    private func handleCheckResult(_ id: UUID, _ alive: Bool, _ proxyDisplay: String) {
        let wasAlive = aliveState[id]
        if alive {
            failCounts[id] = 0
            if wasAlive == false {
                appendLog("Прокси \(proxyDisplay) снова работает.")
            }
        } else {
            failCounts[id, default: 0] += 1
            if (failCounts[id] ?? 0) >= settings.failThreshold {
                // >= а не ==: чтобы программы, добавленные ПОСЛЕ смерти прокси, тоже переключались
                failoverFrom(id)
            }
        }
        aliveState[id] = alive
    }

    /// Прокси упал (2 проверки подряд) → у всех программ с авто-переключением выбрать другой рабочий прокси
    private func failoverFrom(_ deadId: UUID) {
        guard let dead = proxies.first(where: { $0.id == deadId }) else { return }
        let targets = programs.filter { $0.autoFailover && $0.proxyId == deadId }
        guard !targets.isEmpty else {
            appendLog("Прокси \(dead.display) не отвечает.")
            return
        }
        guard let repl = proxies.first(where: { $0.id != deadId && $0.alive == true }) else {
            appendLog("⚠️ Прокси \(dead.display) не отвечает, а рабочих запасных нет.")
            if settings.autoRestartGost {
                for prog in targets where procsContains(prog.id) {
                    let n = (gostRetries[prog.id] ?? 0) + 1
                    if n <= settings.gostMaxRetries {
                        gostRetries[prog.id] = n
                        appendLog("↻ «\(prog.name)»: ретрай \(n)/\(settings.gostMaxRetries) — перезапуск моста на том же прокси")
                        restartBridge(prog.id)
                    }
                }
            }
            return
        }
        for prog in targets {
            // анти-пинг-понг: одной программе — не чаще раза в 3 минуты
            if let at = lastFailoverAt[prog.id], Date().timeIntervalSince(at) < 180 { continue }
            // и не переключаем повторно с того же мёртвого прокси
            guard lastFailoverFor[prog.id] != deadId else { continue }
            lastFailoverFor[prog.id] = deadId
            lastFailoverAt[prog.id] = Date()
            if let i = programs.firstIndex(where: { $0.id == prog.id }) {
                programs[i].proxyId = repl.id
            }
            save()
            let runningSomewhere = procsContains(prog.id) || adoptedIds.contains(prog.id)
            if runningSomewhere {
                restartBridge(prog.id)
                appendLog("🔀 «\(prog.name)»: \(dead.display) не отвечает → мост переключён на \(repl.display)\(repl.country.isEmpty ? "" : " (\(repl.country))")")
            } else {
                appendLog("«\(prog.name)»: \(dead.display) не отвечает → выбран \(repl.display) (мост ещё не запущен)")
            }
        }
    }

    // MARK: журнал

    func appendLog(_ s: String) {
        let line = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return }
        logText += line + "\n"
        if logText.count > 20000 { logText = String(logText.suffix(12000)) }
    }

    // MARK: сохранение

    func save() {
        let cfg = AppConfig(proxies: proxies, programs: programs, settings: settings)
        if let data = try? JSONEncoder().encode(cfg) {
            try? data.write(to: configURL, options: .atomic)
        }
    }

    /// Первый запуск: импорт из старого gost-bridge (~/.local/share/gost-bridge/proxies.txt)
    private func importLegacy() {
        let path = NSString(string: "~/.local/share/gost-bridge/proxies.txt").expandingTildeInPath
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return }
        var n = 1
        for line in text.components(separatedBy: .newlines) {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard !t.isEmpty, !t.hasPrefix("#"),
                  let c = URLComponents(string: t), let host = c.host else { continue }
            proxies.append(ProxyConfig(
                name: "Прокси \(n)",
                scheme: c.scheme ?? "socks5",
                host: host,
                port: c.port ?? 1080,
                user: c.user ?? "",
                pass: c.password ?? ""))
            n += 1
        }
        if !proxies.isEmpty {
            var pg = ProgramConfig(name: "Antigravity", localPort: 8848, proxyId: proxies[0].id)
            pg.appPath = Self.appPathIfExists(["/Applications/Antigravity.app", "/Applications/Antigravity IDE.app"])
            programs.append(pg)
            var ch = ProgramConfig(name: "Chrome", localPort: 8849, proxyId: proxies[0].id)
            ch.appPath = Self.appPathIfExists(["/Applications/Google Chrome.app"])
            programs.append(ch)
            save()
            appendLog("Импортировано \(proxies.count) прокси из старого gost-bridge.")
        }
    }

    static func appPathIfExists(_ paths: [String]) -> String {
        paths.first { FileManager.default.fileExists(atPath: $0) } ?? ""
    }

    // MARK: прокси — правки

    func upsertProxy(_ p: ProxyConfig) {
        if let i = proxies.firstIndex(where: { $0.id == p.id }) {
            proxies[i] = p
        } else {
            proxies.append(p)
        }
        save()
    }

    func deleteProxy(_ p: ProxyConfig) {
        proxies.removeAll { $0.id == p.id }
        for i in programs.indices where programs[i].proxyId == p.id { programs[i].proxyId = nil }
        save()
    }

    // MARK: программы — правки

    func upsertProgram(_ pg: ProgramConfig) {
        if let i = programs.firstIndex(where: { $0.id == pg.id }) {
            programs[i] = pg
            if !procsContains(pg.id) && !adoptedIds.contains(pg.id) { programs[i].running = false }
        } else {
            programs.append(pg)
        }
        if pg.routeMode == "domains" { writePacFile(pg) }
        save()
    }

    func deleteProgram(_ pg: ProgramConfig) {
        desired[pg.id] = false
        gostRetries[pg.id] = 0
        procsGet(pg.id)?.terminate()
        procsSet(pg.id, nil)
        programs.removeAll { $0.id == pg.id }
        save()
    }

    // MARK: проверка прокси (curl через прокси → выходной IP и страна)

    func testProxy(_ proxy: ProxyConfig) {
        let id = proxy.id
        setTest(id, "проверяю…", nil, keepCountry: true)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let t0 = Date()
            let ip = self.curlThrough(proxy, url: "https://api.ipify.org", timeout: "10")
            DispatchQueue.main.async {
                if let ip, ip.contains(".") {
                    let ms = Int(Date().timeIntervalSince(t0) * 1000)
                    let cc = self.curlThrough(proxy, url: "http://ip-api.com/json/?fields=countryCode", timeout: "8")
                        .flatMap { s -> String? in
                            guard let d = s.data(using: .utf8),
                                  let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
                            return j["countryCode"] as? String
                        }
                    self.setTest(id, "\(ip) · \(ms) мс", true, country: cc, keepCountry: false)
                    self.appendLog("Проверка \(proxy.display): OK, выходной IP \(ip)\(cc.map { " (\($0))" } ?? ""), \(ms) мс")
                    self.handleCheckResult(id, true, proxy.display)
                } else {
                    self.setTest(id, "не отвечает", false, country: nil, keepCountry: true)
                    self.appendLog("Проверка \(proxy.display): не отвечает")
                    self.handleCheckResult(id, false, proxy.display)
                }
            }
        }
    }

    /// Один curl через прокси, блокирующий — вызывать не с главного потока
    private func curlThrough(_ proxy: ProxyConfig, url: String, timeout: String) -> String? {
        let scheme = proxy.scheme == "socks5" ? "socks5h" : "http"
        let proxyArg = scheme + String(proxy.upstreamURL.dropFirst(proxy.scheme.count))
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        p.arguments = ["-s", "--max-time", timeout, "-x", proxyArg, url]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        do {
            try p.run()
            let d = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            guard p.terminationStatus == 0 else { return nil }
            return String(data: d, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            return nil
        }
    }

    private func setTest(_ id: UUID, _ s: String, _ ok: Bool?, country: String? = nil, keepCountry: Bool = false) {
        if let i = proxies.firstIndex(where: { $0.id == id }) {
            proxies[i].lastTest = s
            proxies[i].alive = ok
            if !keepCountry {
                proxies[i].country = country ?? ""
            } else if let country {
                proxies[i].country = country
            }
        }
    }

    // MARK: мосты (gost)

    func toggleBridge(_ prog: ProgramConfig) {
        if procsContains(prog.id) { stopBridge(prog) } else { startBridge(prog) }
    }

    func startBridge(_ prog: ProgramConfig) {
        let id = prog.id
        // блокирующая работа — не на UI-потоке
        workQueue.async { [weak self] in
            self?.startBridgeBlocking(id)
        }
    }

    private func startBridgeBlocking(_ id: UUID) {
        guard !procsContains(id) else { return }
        guard let prog = programs.first(where: { $0.id == id }) else { return }
        guard let proxy = proxies.first(where: { $0.id == prog.proxyId }) else {
            DispatchQueue.main.async { self.appendLog("«\(prog.name)»: не выбран прокси — мост не запущен.") }
            return
        }
        // порт занят? если это старый gost — прибиваем и занимаем порт
        if let pid = Self.pidListening(prog.localPort) {
            let cmd = Self.commandLine(pid).lowercased()
            if cmd.contains("gost") {
                DispatchQueue.main.async { self.appendLog("Порт \(prog.localPort) занят старым gost (pid \(pid)) — перезапускаю мост на нём.") }
                let kill = Process()
                kill.executableURL = URL(fileURLWithPath: "/usr/bin/kill")
                kill.arguments = [pid]
                try? kill.run()
                kill.waitUntilExit()
                Thread.sleep(forTimeInterval: 0.6)
                DispatchQueue.main.async { self.adoptedIds.remove(id) }
            } else {
                DispatchQueue.main.async { self.appendLog("✖ Порт \(prog.localPort) занят другим приложением (pid \(pid)) — выбери другой порт в настройках программы.") }
                return
            }
        }
        guard !procsContains(id) else { return } // пока убивали, мог запуститься повторно
        let p = Process()
        p.executableURL = URL(fileURLWithPath: gostPath)
        p.arguments = ["-L", "http://127.0.0.1:\(prog.localPort)", "-F", proxy.upstreamURL]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            if !data.isEmpty, let s = String(data: data, encoding: .utf8) {
                DispatchQueue.main.async { self?.appendLog(s) }
            }
        }
        p.terminationHandler = { [weak self] proc in
            pipe.fileHandleForReading.readabilityHandler = nil
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.procsSet(id, nil)
                self.markRunning(id, false)
                self.appendLog("Мост остановлен: 127.0.0.1:\(prog.localPort) (код \(proc.terminationStatus))")
                // ретрай: мост должен работать, но gost умер сам (обрыв, сбой)
                guard self.desired[id] == true else { return }
                let maxRetries = self.settings.autoRestartGost ? self.settings.gostMaxRetries : 0
                let n = (self.gostRetries[id] ?? 0) + 1
                if n <= maxRetries {
                    self.gostRetries[id] = n
                    self.appendLog("↻ «\(prog.name)»: ретрай моста \(n)/\(maxRetries) через 3 сек")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                        guard let self, self.desired[id] == true, !self.procsContains(id) else { return }
                        self.startBridge(ProgramConfig(id: id))
                    }
                } else if maxRetries > 0 {
                    self.appendLog("✖ «\(prog.name)»: ретраи моста исчерпаны (\(maxRetries)). Включи снова галкой.")
                }
            }
        }
        do {
            try p.run()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.procsSet(id, p)
                self.markRunning(id, true)
                self.desired[id] = true
                self.gostRetries[id] = 0
                self.appendLog("Мост запущен: 127.0.0.1:\(prog.localPort) → \(proxy.scheme)://\(proxy.display) («\(prog.name)»)")
                // мост проработал стабильно полторы минуты — счётчик ретраев сбрасывается
                DispatchQueue.main.asyncAfter(deadline: .now() + 90) { [weak self] in
                    guard let self else { return }
                    if self.procsContains(id), self.desired[id] == true { self.gostRetries[id] = 0 }
                }
            }
        } catch {
            DispatchQueue.main.async { self.appendLog("Ошибка запуска gost: \(error.localizedDescription)") }
        }
    }

    func stopBridge(_ prog: ProgramConfig) {
        let id = prog.id
        let name = prog.name
        let port = prog.localPort
        desired[id] = false
        gostRetries[id] = 0
        if let p = procsGet(id) {
            p.terminate()
        } else if adoptedIds.contains(id) {
            // мост от прошлого запуска приложения — останавливаем по порту
            workQueue.async { [weak self] in
                if let pid = Self.pidListening(port) {
                    let kill = Process()
                    kill.executableURL = URL(fileURLWithPath: "/usr/bin/kill")
                    kill.arguments = [pid]
                    try? kill.run()
                    kill.waitUntilExit()
                }
                DispatchQueue.main.async { [weak self] in
                    self?.adoptedIds.remove(id)
                    self?.appendLog("Мост «\(name)» остановлен (был запущен раньше).")
                    self?.markRunning(id, false)
                }
            }
        }
    }

    /// Смена прокси на работающем мосту — перезапуск gost на том же порту
    func restartBridge(_ id: UUID) {
        if let p = procsGet(id) {
            p.terminate()
        } else if adoptedIds.contains(id) {
            let port = programs.first(where: { $0.id == id })?.localPort ?? 0
            if port > 0 {
                workQueue.async { [weak self] in
                    guard let self else { return }
                    if let pid = Self.pidListening(port) {
                        let kill = Process()
                        kill.executableURL = URL(fileURLWithPath: "/usr/bin/kill")
                        kill.arguments = [pid]
                        try? kill.run()
                        kill.waitUntilExit()
                    }
                    DispatchQueue.main.async { self.adoptedIds.remove(id) }
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, !self.procsContains(id) else { return }
            self.startBridge(ProgramConfig(id: id))
        }
    }

    private func markRunning(_ id: UUID, _ v: Bool) {
        if let i = programs.firstIndex(where: { $0.id == id }) { programs[i].running = v }
        if initDone {
            NotificationCenter.default.post(name: .bridgeStateChanged, object: nil)
        }
    }

    // MARK: PAC — режим «только сайты из списка»

    private func pacPath(_ prog: ProgramConfig) -> String {
        configURL.deletingLastPathComponent().appendingPathComponent("pac-\(prog.localPort).pac").path
    }

    private func writePacFile(_ prog: ProgramConfig) {
        let domains = prog.domains.map { d -> String in
            var s = d.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            for pref in ["http://", "https://", "*.", "www.", "/"] {
                s = s.replacingOccurrences(of: pref, with: "")
            }
            s = s.replacingOccurrences(of: "*", with: "")
            return s
        }.filter { !$0.isEmpty }
        var js = "function FindProxyForURL(url, host) {\n"
        js += "  var bridge = \"PROXY 127.0.0.1:\(prog.localPort)\";\n"
        for d in domains {
            js += "  if (host === \"\(d)\" || shExpMatch(host, \"*.\(d)\")) return bridge;\n"
        }
        js += "  return \"DIRECT\";\n}\n"
        try? js.write(toFile: pacPath(prog), atomically: true, encoding: .utf8)
    }

    // MARK: запуск приложения через мост

    /// Chromium-семейство (Chrome/Edge/Electron-приложения): прокси им достаточно флагами,
    /// поэтому их можно запускать через LaunchServices (open -n) — тогда TCC-запросы
    /// (Фото, папки) подписываются самим приложением, а не мостом
    static func isChromiumBundle(_ appPath: String) -> Bool {
        guard appPath.hasSuffix(".app") else { return false }
        let fw = appPath + "/Contents/Frameworks"
        for f in ["Google Chrome Framework.framework", "Chromium Framework.framework",
                  "Electron Framework.framework", "Google Chrome for Testing.framework"] {
            if FileManager.default.fileExists(atPath: fw + "/" + f) { return true }
        }
        return false
    }

    func launchProgram(_ prog: ProgramConfig) {
        let id = prog.id
        // мост не запущен — не отказываем, а сами включаем мост и запускаем приложение
        if !procsContains(id) && !adoptedIds.contains(id) {
            appendLog("«\(prog.name)»: мост не был запущен — включаю мост и запускаю приложение.")
            startBridge(ProgramConfig(id: id))
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                guard let self, let fresh = self.programs.first(where: { $0.id == id }) else { return }
                self.launchAppNow(fresh)
            }
            return
        }
        launchAppNow(prog)
    }

    private func launchAppNow(_ prog: ProgramConfig) {
        guard !prog.appPath.isEmpty else {
            appendLog("«\(prog.name)»: не указано приложение.")
            return
        }
        let lowerApp = prog.appPath.lowercased()
        let needsEnv = !prog.noProxyEnv && (lowerApp.contains("opencode") || !prog.appPath.hasSuffix(".app"))
        let chromium = Self.isChromiumBundle(prog.appPath)
        if prog.noProxyEnv {
            // приложению прокси не нужен (сам работает из РФ): чистый запуск без переменных и флагов
            appendLog("«\(prog.name)»: запуск без прокси-переменных (прямой доступ).")
        }
        if !prog.noProxyEnv, needsEnv, chromium {
            // Chromium-семейство: через LaunchServices (-n = новый экземпляр), флаги прокси/профиля
            // передаются аргументами; переменные окружения не нужны
            let open = Process()
            open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            var oargs = ["-n", "-a", prog.appPath, "--args"]
            oargs += prog.launchArgs
                .replacingOccurrences(of: "{port}", with: String(prog.localPort))
                .components(separatedBy: .whitespaces)
                .filter { !$0.isEmpty }
            if prog.noProxyEnv {
                oargs = oargs.filter { !$0.contains("--proxy-server") && !$0.contains("--proxy-pac-url") }
            }
            if prog.routeMode == "domains" && !prog.noProxyEnv {
                writePacFile(prog)
                oargs = oargs.filter { !$0.contains("--proxy-server") }
                oargs.append("--proxy-pac-url=file://\(pacPath(prog))")
            }
            if prog.separateProfile {
                let profileDir = configURL.deletingLastPathComponent()
                    .appendingPathComponent("profiles", isDirectory: true)
                    .appendingPathComponent("port-\(prog.localPort)")
                try? FileManager.default.createDirectory(at: profileDir, withIntermediateDirectories: true)
                oargs.append("--user-data-dir=\(profileDir.path)")
                oargs.append("--no-first-run")
                oargs.append("--no-default-browser-check")
            }
            open.arguments = oargs
            do {
                try open.run()
                appendLog("Запущено приложение «\(prog.name)» через мост http://127.0.0.1:\(prog.localPort) (LaunchServices).")
            } catch {
                appendLog("Ошибка запуска «\(prog.name)»: \(error.localizedDescription)")
            }
            return
        }
        var exeURL: URL?
        if prog.appPath.hasSuffix(".app") {
            if let b = Bundle(url: URL(fileURLWithPath: prog.appPath)) {
                exeURL = b.executableURL
            }
            if exeURL == nil {
                let bin = (prog.appPath as NSString).lastPathComponent.replacingOccurrences(of: ".app", with: "")
                exeURL = URL(fileURLWithPath: prog.appPath + "/Contents/MacOS/" + bin)
            }
        } else {
            exeURL = URL(fileURLWithPath: prog.appPath)
        }
        guard let url = exeURL, FileManager.default.fileExists(atPath: url.path) else {
            appendLog("«\(prog.name)»: не найден исполняемый файл приложения.")
            return
        }

        let p = Process()
        p.executableURL = url
        let bridge = "http://127.0.0.1:\(prog.localPort)"
        var env = ProcessInfo.processInfo.environment
        if prog.noProxyEnv {
            for k in ["HTTP_PROXY", "HTTPS_PROXY", "http_proxy", "https_proxy", "ALL_PROXY", "all_proxy"] {
                env.removeValue(forKey: k)
            }
            appendLog("«\(prog.name)»: прямой запуск без прокси-переменных.")
        } else {
            // ALL_PROXY не ставим: ломает локальную связь UI↔сервер у CLI/GUI-приложений
            for k in ["HTTP_PROXY", "HTTPS_PROXY", "http_proxy", "https_proxy"] {
                env[k] = bridge
            }
            env["NO_PROXY"] = "localhost,127.0.0.1,::1,opencode.ai,*.opencode.ai,api.opencode.ai"
        }
        p.environment = env
        var args = prog.launchArgs
            .replacingOccurrences(of: "{port}", with: String(prog.localPort))
            .components(separatedBy: .whitespaces)
            .filter { !$0.isEmpty }
        if prog.noProxyEnv {
            args = args.filter { !$0.contains("--proxy-server") && !$0.contains("--proxy-pac-url") }
        }
        if prog.routeMode == "domains" && !prog.noProxyEnv {
            // только сайты из списка: PAC-файл вместо --proxy-server (работает в Chromium-приложениях)
            writePacFile(prog)
            args = args.filter { !$0.contains("--proxy-server") }
            args.append("--proxy-pac-url=file://\(pacPath(prog))")
        }
        if prog.separateProfile {
            // отдельный профиль: иначе уже запущенный Chrome/Electron перехватит запуск
            // и откроет окно БЕЗ прокси
            let profileDir = configURL.deletingLastPathComponent()
                .appendingPathComponent("profiles", isDirectory: true)
                .appendingPathComponent("port-\(prog.localPort)")
            try? FileManager.default.createDirectory(at: profileDir, withIntermediateDirectories: true)
            args.append("--user-data-dir=\(profileDir.path)")
            args.append("--no-first-run")
            args.append("--no-default-browser-check")
        }
        if !args.isEmpty { p.arguments = args }
        do {
            try p.run()
            appendLog("Запущено приложение «\(prog.name)» через мост \(bridge).")
        } catch {
            appendLog("Ошибка запуска «\(prog.name)»: \(error.localizedDescription)")
        }
    }

    func copyBridgeAddress(_ prog: ProgramConfig) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("http://127.0.0.1:\(prog.localPort)", forType: .string)
        appendLog("Адрес моста «\(prog.name)» скопирован.")
    }
}

// MARK: — Главный экран

struct ContentView: View {
    @ObservedObject var m = BridgeManager.shared
    @State private var proxyEditor: ProxyConfig?
    @State private var showProxySheet = false
    @State private var programEditor: ProgramConfig?
    @State private var showProgramSheet = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                proxyPane
                    .frame(minWidth: 400, maxWidth: 500)
                Divider()
                programPane
            }
            Divider()
            logPane
        }
        .frame(minWidth: 1080, minHeight: 640)
        .sheet(isPresented: $showProxySheet) { ProxySheet(editing: proxyEditor) }
        .sheet(isPresented: $showProgramSheet) { ProgramSheet(editing: programEditor) }
    }

    // MARK: панель прокси

    private var proxyPane: some View {
        VStack(spacing: 8) {
            HStack {
                Text("Прокси").font(.headline)
                Spacer()
                Button {
                    for p in m.proxies { m.testProxy(p) }
                } label: {
                    Label("Проверить все", systemImage: "bolt.horizontal")
                }
                Button {
                    proxyEditor = nil
                    showProxySheet = true
                } label: {
                    Label("Добавить", systemImage: "plus")
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)

            if m.proxies.isEmpty {
                VStack(spacing: 6) {
                    Text("Прокси пока нет").foregroundStyle(.secondary)
                    Text("Добавь SOCKS5 или HTTP прокси — это серверы, через которые пойдёт трафик.").font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach($m.proxies) { $p in
                        ProxyRow(
                            p: $p,
                            onTest: { m.testProxy(p) },
                            onEdit: { proxyEditor = p; showProxySheet = true },
                            onDelete: { m.deleteProxy(p) })
                    }
                }
                .listStyle(.inset)
            }
        }
    }

    // MARK: панель программ

    private var programPane: some View {
        VStack(spacing: 8) {
            HStack {
                Text("Программы").font(.headline)
                Spacer()
                Text("Мост = локальный порт, который смотрит на выбранный прокси").font(.caption).foregroundStyle(.secondary)
                Button {
                    programEditor = nil
                    showProgramSheet = true
                } label: {
                    Label("Добавить", systemImage: "plus")
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)

            if m.programs.isEmpty {
                VStack(spacing: 6) {
                    Text("Программ пока нет").foregroundStyle(.secondary)
                    Text("Добавь приложение (например Antigravity) и укажи порт моста.").font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach($m.programs) { $p in
                        ProgramRow(
                            p: $p,
                            proxies: m.proxies,
                            onEdit: { programEditor = p; showProgramSheet = true },
                            onDelete: { m.deleteProgram(p) })
                        .onChange(of: p.proxyId) { _ in
                            m.save()
                            if p.running { m.restartBridge(p.id) }
                        }
                    }
                }
                .listStyle(.inset)
            }
        }
    }

    // MARK: журнал

    private var logPane: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Журнал").font(.headline)
                Spacer()
                Button("⚙ Настройки") {
                    AppDelegate.shared?.showSettings()
                }
                .controlSize(.small)
                Text("gost: \(m.gostPath)").font(.caption2).foregroundStyle(.secondary)
            }
            ScrollViewReader { r in
                ScrollView {
                    VStack(alignment: .leading) {
                        Text(m.logText)
                            .font(.system(size: 11, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                        Color.clear.frame(height: 1).id("logBottom")
                    }
                }
                .onChange(of: m.logText) { _ in r.scrollTo("logBottom") }
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .frame(height: 150)
    }
}

// MARK: — Строки списков

struct ProxyRow: View {
    @Binding var p: ProxyConfig
    let onTest: () -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void

    private var dotColor: Color {
        guard let a = p.alive else { return .gray }
        return a ? .green : .red
    }

    /// Флаг по коду страны (🇺🇸 из "US")
    static func flag(_ cc: String) -> String {
        guard cc.count == 2 else { return "" }
        let base: UInt32 = 0x1F1E6
        var s = ""
        for ch in cc.uppercased().unicodeScalars {
            guard let scalar = UnicodeScalar(base + ch.value - 65) else { return "" }
            s.unicodeScalars.append(scalar)
        }
        return s
    }

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(dotColor).frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 2) {
                Text(p.name.isEmpty ? p.display : p.name).fontWeight(.medium)
                Text("\(p.scheme.uppercased()) · \(p.display)\(p.user.isEmpty ? "" : " · авторизация")\(p.country.isEmpty ? "" : " · \(Self.flag(p.country)) \(p.country)")")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Text(p.lastTest.isEmpty ? "не проверен" : p.lastTest)
                .font(.caption)
                .foregroundColor(p.alive == true ? .green : (p.alive == false ? .red : nil))
            Button(action: onTest) { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.borderless).help("Проверить: выходной IP и задержка")
            Button(action: onEdit) { Image(systemName: "pencil") }
                .buttonStyle(.borderless).help("Изменить")
            Button(action: onDelete) { Image(systemName: "trash") }
                .buttonStyle(.borderless).help("Удалить")
        }
        .padding(.vertical, 2)
    }
}

struct ProgramRow: View {
    @Binding var p: ProgramConfig
    let proxies: [ProxyConfig]
    let onEdit: () -> Void
    let onDelete: () -> Void
    @ObservedObject var m = BridgeManager.shared

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(p.running ? .green : .gray).frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 2) {
                Text(p.name).fontWeight(.medium)
                Text("мост: 127.0.0.1:\(p.localPort)\(p.autoFailover ? " · ⟳ авто" : "")")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Picker("", selection: $p.proxyId) {
                Text("— прокси не выбран —").tag(UUID?.none)
                ForEach(proxies) { px in
                    Text(px.name).tag(UUID?.some(px.id))
                }
            }
            .labelsHidden()
            .frame(width: 180)

            Toggle("", isOn: Binding(
                get: { m.programs.first(where: { $0.id == p.id })?.running ?? false },
                set: { _ in m.toggleBridge(p) }
            ))
            .toggleStyle(.checkbox)
            .labelsHidden()
            .help(p.running ? "Галка = мост работает. Сними, чтобы остановить" : "Поставь галку, чтобы запустить мост")

            Button {
                m.launchProgram(p)
            } label: {
                Label("Приложение", systemImage: "play")
            }
            .disabled(p.appPath.isEmpty)
            .help("Запустить приложение через мост (с HTTP_PROXY и --proxy-server)")

            Button {
                m.copyBridgeAddress(p)
            } label: {
                Image(systemName: "doc.on.doc")
            }
            .buttonStyle(.borderless)
            .help("Скопировать адрес моста — вписать в настройки программы вручную")

            Button(action: onEdit) { Image(systemName: "pencil") }
                .buttonStyle(.borderless).help("Изменить")
            Button(action: onDelete) { Image(systemName: "trash") }
                .buttonStyle(.borderless).help("Удалить")
        }
        .padding(.vertical, 2)
    }
}

// MARK: — Форма прокси

struct ProxySheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var m = BridgeManager.shared
    let editing: ProxyConfig?

    @State private var name: String
    @State private var scheme: String
    @State private var host: String
    @State private var port: Int
    @State private var user: String
    @State private var pass: String

    static let portFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.allowsFloats = false
        return f
    }()

    init(editing: ProxyConfig?) {
        self.editing = editing
        _name = State(initialValue: editing?.name ?? "")
        _scheme = State(initialValue: editing?.scheme ?? "socks5")
        _host = State(initialValue: editing?.host ?? "")
        _port = State(initialValue: editing?.port ?? 1080)
        _user = State(initialValue: editing?.user ?? "")
        _pass = State(initialValue: editing?.pass ?? "")
    }

    var body: some View {
        VStack(spacing: 16) {
            Text(editing == nil ? "Новый прокси" : "Изменить прокси").font(.headline)
            Form {
                TextField("Название", text: $name)
                Picker("Тип", selection: $scheme) {
                    Text("SOCKS5").tag("socks5")
                    Text("HTTP").tag("http")
                }
                .pickerStyle(.segmented)
                TextField("Хост, например 45.154.59.247", text: $host)
                TextField("Порт", value: $port, formatter: Self.portFormatter)
                TextField("Логин (если есть)", text: $user)
                SecureField("Пароль (если есть)", text: $pass)
            }
            .frame(width: 400)
            HStack {
                Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Сохранить") {
                    var p = editing ?? ProxyConfig()
                    p.name = name.isEmpty ? host : name
                    p.scheme = scheme
                    p.host = host
                    p.port = port
                    p.user = user
                    p.pass = pass
                    p.lastTest = ""
                    p.alive = nil
                    m.upsertProxy(p)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(host.isEmpty || port <= 0)
            }
            .frame(width: 400)
        }
        .padding()
    }
}

// MARK: — Известные приложения (пресеты)

struct KnownApp {
    let name: String
    let path: String
    let args: String

    static func expand(_ p: String) -> String { NSString(string: p).expandingTildeInPath }

    /// Известные AI-приложения и браузеры; тап по чипу подставляет имя, путь и аргументы.
    /// OpenCode на mac — CLI (без терминала из GUI не запустить), предлагаем только на Windows.
    static let all: [KnownApp] = [
        KnownApp(name: "ChatGPT", path: "/Applications/ChatGPT.app", args: ""),
        KnownApp(name: "Claude", path: "/Applications/Claude.app", args: "--proxy-server=http://127.0.0.1:{port}"),
        KnownApp(name: "Antigravity", path: "/Applications/Antigravity.app", args: "--proxy-server=http://127.0.0.1:{port}"),
        KnownApp(name: "Chrome", path: "/Applications/Google Chrome.app", args: "--proxy-server=http://127.0.0.1:{port}"),
        KnownApp(name: "Edge", path: "/Applications/Microsoft Edge.app", args: "--proxy-server=http://127.0.0.1:{port}"),
    ]

    static var detected: [KnownApp] {
        all.filter { FileManager.default.fileExists(atPath: expand($0.path)) }
    }
}

// MARK: — Форма программы

struct ProgramSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var m = BridgeManager.shared
    let editing: ProgramConfig?

    @State private var name: String
    @State private var localPort: Int
    @State private var proxyId: UUID?
    @State private var appPath: String
    @State private var launchArgs: String
    @State private var autoFailover: Bool
    @State private var routeMode: String
    @State private var domainsText: String
    @State private var separateProfile: Bool
    @State private var noProxyEnv: Bool

    static let portFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.allowsFloats = false
        return f
    }()

    init(editing: ProgramConfig?) {
        self.editing = editing
        _name = State(initialValue: editing?.name ?? "")
        _localPort = State(initialValue: editing?.localPort ?? 8850)
        _proxyId = State(initialValue: editing?.proxyId)
        _appPath = State(initialValue: editing?.appPath ?? "")
        _launchArgs = State(initialValue: editing?.launchArgs ?? "--proxy-server=http://127.0.0.1:{port}")
        _autoFailover = State(initialValue: editing?.autoFailover ?? true)
        _routeMode = State(initialValue: editing?.routeMode ?? "all")
        _domainsText = State(initialValue: editing?.domains.joined(separator: "\n") ?? "")
        _separateProfile = State(initialValue: editing?.separateProfile ?? true)
        _noProxyEnv = State(initialValue: editing?.noProxyEnv ?? false)
    }

    var body: some View {
        VStack(spacing: 16) {
            Text(editing == nil ? "Новая программа" : "Изменить программу").font(.headline)
            let known = KnownApp.detected
            if !known.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Известные приложения — кликни, всё подставится:").font(.caption).foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(known, id: \.path) { app in
                                Button(app.name) {
                                    name = app.name
                                    appPath = KnownApp.expand(app.path)
                                    launchArgs = app.args
                                }
                                .controlSize(.small)
                            }
                        }
                    }
                }
                .frame(width: 480, alignment: .leading)
            }
            Form {
                TextField("Название, например Antigravity", text: $name)
                TextField("Локальный порт моста", value: $localPort, formatter: Self.portFormatter)
                Picker("Прокси", selection: $proxyId) {
                    Text("— не выбран —").tag(UUID?.none)
                    ForEach(m.proxies) { px in
                        Text(px.name).tag(UUID?.some(px.id))
                    }
                }
                HStack {
                    TextField("Приложение (.app)", text: $appPath)
                    Button("Выбрать…") {
                        let panel = NSOpenPanel()
                        panel.canChooseFiles = true
                        panel.canChooseDirectories = false
                        panel.allowedContentTypes = [.application]
                        panel.directoryURL = URL(fileURLWithPath: "/Applications")
                        if panel.runModal() == .OK, let u = panel.url {
                            appPath = u.path
                        }
                    }
                }
                TextField("Аргументы запуска, {port} = порт моста", text: $launchArgs)
                Picker("Трафик", selection: $routeMode) {
                    Text("Весь через прокси").tag("all")
                    Text("Только сайты из списка").tag("domains")
                }
                if routeMode == "domains" {
                    VStack(alignment: .leading, spacing: 2) {
                        TextEditor(text: $domainsText)
                            .font(.system(size: 12, design: .monospaced))
                            .frame(height: 88)
                            .overlay(
                                RoundedRectangle(cornerRadius: 4)
                                    .stroke(Color.secondary.opacity(0.35), lineWidth: 1)
                            )
                        Text("По одному в строке: google.com, *.googleapis.com, gstatic.com — остальной трафик пойдёт напрямую.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("⟳ Автопереключение на другой прокси, если этот упал", isOn: $autoFailover)
                    Toggle("Отдельный профиль (для Chrome/Electron: уже запущенная копия перехватывает запуск и прокси не применяется; в новом профиле нужно заново залогиниться)", isOn: $separateProfile)
                    Toggle("Без прокси-переменных (приложение само работает из РФ — например opencode)", isOn: $noProxyEnv)
                    Text("«Приложение» запустит программу с HTTP_PROXY/HTTPS_PROXY на мост и с аргументами выше (--proxy-server для Chromium-приложений). Режим «Только сайты» подменяет --proxy-server на PAC-файл. «Без прокси-переменных» — прямой запуск для приложений, которым прокси не нужен.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 480)
            HStack {
                Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Сохранить") {
                    var pg = editing ?? ProgramConfig()
                    pg.name = name
                    pg.localPort = localPort
                    pg.proxyId = proxyId
                    pg.appPath = appPath
                    pg.launchArgs = launchArgs
                    pg.autoFailover = autoFailover
                    pg.routeMode = routeMode
                    pg.domains = domainsText
                        .components(separatedBy: .newlines)
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                        .filter { !$0.isEmpty }
                    pg.separateProfile = separateProfile
                    pg.noProxyEnv = noProxyEnv
                    m.upsertProgram(pg)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.isEmpty || localPort <= 0)
            }
            .frame(width: 480)
        }
        .padding()
    }
}

// MARK: — Мини-панель (менюбар)

struct MiniPanelView: View {
    @ObservedObject var m = BridgeManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Circle()
                    .fill(m.programs.contains { $0.running } ? Color.green : Color.gray)
                    .frame(width: 8, height: 8)
                Text("AIVA Proxy Bridge").font(.headline)
                Spacer()
                let running = m.programs.filter { $0.running }.count
                Text(running > 0 ? "мостов запущено: \(running)" : "мосты выключены")
                    .font(.caption)
                    .foregroundColor(running > 0 ? .green : .secondary)
            }
            Text("прокси-мост от Дмитрия · AIVA24").font(.caption2).foregroundStyle(.secondary)
            if m.programs.isEmpty {
                Text("Программ нет — добавь их в полном окне").font(.caption).foregroundStyle(.secondary)
            }
            ForEach($m.programs) { $p in
                MiniProgramRow(p: $p)
                    .onChange(of: p.proxyId) { _ in
                        m.save()
                        if p.running { m.restartBridge(p.id) }
                    }
            }
            Divider()
            HStack {
                Button("Полное окно") {
                    AppDelegate.shared?.showMainWindow()
                }
                Spacer()
                Button("Настройки") {
                    AppDelegate.shared?.showSettings()
                }
                Button("Обновления") {
                    AppDelegate.shared?.checkUpdates()
                }
                Button("Выход") {
                    NSApp.terminate(nil)
                }
            }
        }
        .padding(12)
        .frame(width: 360)
    }
}

struct MiniProgramRow: View {
    @Binding var p: ProgramConfig
    @ObservedObject var m = BridgeManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Toggle("", isOn: Binding(
                    get: { m.programs.first(where: { $0.id == p.id })?.running ?? false },
                    set: { _ in m.toggleBridge(p) }
                ))
                .toggleStyle(.checkbox)
                .labelsHidden()
                .help(p.running ? "Галка = мост работает. Сними, чтобы остановить" : "Поставь галку, чтобы запустить мост")
                Circle().fill(p.running ? .green : .gray).frame(width: 7, height: 7)
                Text(p.name).fontWeight(.medium)
                Spacer()
                Text(":\(p.localPort)\(p.autoFailover ? " · ⟳" : "")")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Picker("", selection: $p.proxyId) {
                    Text("— нет —").tag(UUID?.none)
                    ForEach(m.proxies) { px in
                        Text(px.name).tag(UUID?.some(px.id))
                    }
                }
                .labelsHidden()
                .frame(maxWidth: .infinity)

                Button {
                    m.launchProgram(p)
                } label: {
                    Image(systemName: "play")
                }
                .controlSize(.small)
                .disabled(p.appPath.isEmpty)
                .help("Запустить приложение через мост")
            }
        }
    }
}

// MARK: — Настройки (ретраи, интервалы)

struct SettingsSheet: View {
    @ObservedObject var m = BridgeManager.shared
    var onClose: (() -> Void)? = nil

    @State private var interval: Int
    @State private var threshold: Int
    @State private var autoRestart: Bool
    @State private var maxRetries: Int

    init(onClose: (() -> Void)? = nil) {
        self.onClose = onClose
        let s = BridgeManager.shared.settings
        _interval = State(initialValue: s.healthIntervalSec)
        _threshold = State(initialValue: s.failThreshold)
        _autoRestart = State(initialValue: s.autoRestartGost)
        _maxRetries = State(initialValue: s.gostMaxRetries)
    }

    var body: some View {
        VStack(spacing: 16) {
            Text("Настройки").font(.headline)
            Form {
                Picker("Проверять прокси каждые", selection: $interval) {
                    Text("30 секунд").tag(30)
                    Text("1 минуту").tag(60)
                    Text("2 минуты").tag(120)
                    Text("5 минут").tag(300)
                }
                Picker("Переключать прокси после неудач подряд", selection: $threshold) {
                    ForEach(1...4, id: \.self) { Text("\($0)").tag($0) }
                }
                Toggle("⟳ Ретраи: перезапускать мост, если gost упал или замен нет", isOn: $autoRestart)
                Picker("Максимум ретраев моста", selection: $maxRetries) {
                    ForEach(1...5, id: \.self) { Text("\($0)").tag($0) }
                }
                Text("Ретрай — мост автоматически поднимается заново на том же порту: gost упал, соединение оборвалось или замен среди прокси нет. Счётчик ретраев сбрасывается, когда мост проработал стабильно 1,5 минуты.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(width: 460)
            HStack {
                if let onClose {
                    Button("Закрыть") { onClose() }.keyboardShortcut(.cancelAction)
                }
                Spacer()
                Button("Сохранить") {
                    var s = m.settings
                    s.healthIntervalSec = interval
                    s.failThreshold = threshold
                    s.autoRestartGost = autoRestart
                    s.gostMaxRetries = maxRetries
                    m.updateSettings(s)
                    onClose?()
                }
                .keyboardShortcut(.defaultAction)
            }
            .frame(width: 460)
        }
        .padding()
    }
}

// MARK: — AppDelegate: статус-иконка в меню-баре, окно по запросу

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    static weak var shared: AppDelegate?

    private var statusItem: NSStatusItem?
    private let popover = NSPopover()
    private var window: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppDelegate.shared = self
        NSApp.setActivationPolicy(.accessory) // без иконки в Dock
        // на случай, если SwiftUI что-то создал — окна при старте быть не должно
        for w in NSApp.windows where w.isVisible { w.orderOut(nil) }

        popover.behavior = .transient
        popover.contentSize = NSSize(width: 360, height: 200)

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = Self.makeStatusIcon(active: false)
        item.button?.action = #selector(statusClicked)
        item.button?.target = self
        statusItem = item

        NotificationCenter.default.addObserver(forName: .bridgeStateChanged, object: nil, queue: .main) { [weak self] _ in
            // асинхронно: во время первого доступа к BridgeManager.shared пост из init не должен
            // синхронно лезть обратно в ещё не созданный синглтон (dispatch_once краш)
            DispatchQueue.main.async { [weak self] in
                self?.refreshStatusIcon()
            }
        }
        refreshStatusIcon()

        // меню-бар может быть переполнен: macOS прячет «лишние» статус-значки.
        // раз в 30 сек проверяем, что наш значок реально на экране; если спрятали — пересоздаём
        // (пересозданный значок встаёт в конец блока, в самое видное место)
        let check = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            self?.ensureStatusItemVisible()
        }
        check.tolerance = 5
    }

    private func ensureStatusItemVisible() {
        guard let button = statusItem?.button else { recreateStatusItem(); return }
        guard let w = button.window else { recreateStatusItem(); return }
        let onScreen = NSScreen.screens.contains { $0.frame.intersects(w.frame) }
        if !onScreen {
            recreateStatusItem()
        }
    }

    private var lastRecreate = Date.distantPast

    private func recreateStatusItem() {
        // не чаще раза в 4 минуты, чтобы не молотить впустую при заполненном баре
        guard Date().timeIntervalSince(lastRecreate) > 240 else { return }
        lastRecreate = Date()
        statusItem = nil // освобождение ссылки убирает старый значок из бара

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = Self.makeStatusIcon(active: BridgeManager.shared.programs.contains { $0.running })
        item.button?.action = #selector(statusClicked)
        item.button?.target = self
        statusItem = item
        BridgeManager.shared.appendLog("Значок в меню-баре пересоздан (macOS прятал его из-за переполнения бара).")
    }


    /// Значок отражает статус: оранжевый — есть запущенные мосты, серый шаблонный — всё выключено
    private func refreshStatusIcon() {
        let running = BridgeManager.shared.programs.filter { $0.running }.count
        statusItem?.button?.image = Self.makeStatusIcon(active: running > 0)
        statusItem?.button?.toolTip = running > 0
            ? "AIVA Proxy Bridge — мостов запущено: \(running)"
            : "AIVA Proxy Bridge — мосты выключены"
    }

    /// Значок в меню-баре: мини-мост (арка с узлами). Выключен — серый шаблонный (подстраивается под тему),
    /// включён — фирменный оранжевый.
    static func makeStatusIcon(active: Bool) -> NSImage {
        let img = NSImage(size: NSSize(width: 18, height: 18))
        img.lockFocus()
        let color = active ? NSColor(red: 1.0, green: 0.23, blue: 0.0, alpha: 1) : NSColor.black
        color.setStroke()
        let arc = NSBezierPath()
        arc.appendArc(withCenter: CGPoint(x: 9, y: 5.5), radius: 5.2,
                      startAngle: 0, endAngle: 180, clockwise: false)
        arc.lineWidth = 2.2
        arc.lineCapStyle = .round
        arc.stroke()
        color.setFill()
        for cx in [9 - 5.2, 9 + 5.2] {
            NSBezierPath(ovalIn: NSRect(x: cx - 1.7, y: 3.8, width: 3.4, height: 3.4)).fill()
        }
        (active ? NSColor.white : color).setFill()
        NSBezierPath(ovalIn: NSRect(x: 9 - 1.5, y: 9.2, width: 3, height: 3)).fill()
        img.unlockFocus()
        img.isTemplate = !active
        return img
    }

    @objc private func statusClicked() {
        guard let button = statusItem?.button else { return }
        if popover.isShown {
            popover.performClose(button)
            return
        }
        popover.contentViewController = NSHostingController(rootView: MiniPanelView())
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    /// Полное окно создаётся и показывается только по запросу
    func showMainWindow() {
        if popover.isShown { popover.performClose(nil) }
        if let w = window {
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1080, height: 680),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable],
                         backing: .buffered, defer: false)
        w.title = "AIVA Proxy Bridge"
        w.contentViewController = NSHostingController(rootView: ContentView())
        w.isReleasedWhenClosed = false
        w.center()
        w.delegate = self
        window = w
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        if (notification.object as? NSWindow) === window { window = nil }
    }

    /// Повторный запуск из Launchpad/лаунчера, когда приложение уже работает, — открываем панель
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMainWindow()
        return false
    }

    // MARK: настройки — отдельное маленькое окно

    private var settingsWindow: NSWindow?

    func showSettings() {
        if popover.isShown { popover.performClose(nil) }
        let w: NSWindow
        if let existing = settingsWindow {
            w = existing
        } else {
            w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 420),
                         styleMask: [.titled, .closable],
                         backing: .buffered, defer: false)
            w.title = "Настройки — AIVA Proxy Bridge"
            w.isReleasedWhenClosed = false
            w.center()
            settingsWindow = w
        }
        w.contentView = NSHostingView(rootView: SettingsSheet(onClose: { [weak self] in
            self?.settingsWindow?.close()
        }))
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: обновления с GitHub Releases

    static let repoOwner = "PuginDmia"
    static let repoName = "aiva-proxy-bridge"
    static var releasesURL: URL {
        URL(string: "https://github.com/\(repoOwner)/\(repoName)/releases/latest")!
    }

    func checkUpdates() {
        let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let api = "https://api.github.com/repos/\(Self.repoOwner)/\(Self.repoName)/releases/latest"
            guard let data = self.httpGet(api),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tag = json["tag_name"] as? String else {
                self.alert("Обновления", "Не удалось связаться с GitHub. Проверь вручную: \(Self.releasesURL.absoluteString)")
                return
            }
            let latest = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
            DispatchQueue.main.async {
                if Self.isNewer(latest, than: current) {
                    let a = NSAlert()
                    a.messageText = "Доступна новая версия \(tag)"
                    a.informativeText = "Установлена: \(current). Открыть страницу загрузки?"
                    a.addButton(withTitle: "Открыть")
                    a.addButton(withTitle: "Позже")
                    NSApp.activate(ignoringOtherApps: true)
                    if a.runModal() == .alertFirstButtonReturn {
                        NSWorkspace.shared.open(Self.releasesURL)
                    }
                } else {
                    self.alert("Обновления", "У тебя последняя версия (\(current)).")
                }
            }
        }
    }

    private func httpGet(_ url: String) -> Data? {
        guard let u = URL(string: url) else { return nil }
        return try? Data(contentsOf: u, options: [.uncached])
    }

    private func alert(_ title: String, _ msg: String) {
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            let a = NSAlert()
            a.messageText = title
            a.informativeText = msg
            a.runModal()
        }
    }

    /// Сравнение версий вида 1.2.3
    static func isNewer(_ a: String, than b: String) -> Bool {
        let av = a.split(separator: ".").map { Int($0) ?? 0 }
        let bv = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(av.count, bv.count) {
            let x = i < av.count ? av[i] : 0
            let y = i < bv.count ? bv[i] : 0
            if x != y { return x > y }
        }
        return false
    }
}

// MARK: — Точка входа: только меню-бар, окно не создаём при старте

@main
struct ProxyBridgeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        Settings { EmptyView() } // минимальная сцена — без окна при запуске
    }
}
