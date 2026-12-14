using System.Diagnostics;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace AIVAProxyBridge;

// —— Модели (совместимы с JSON-конфигом mac-версии) ——

public class ProxyConfig
{
    [JsonPropertyName("id")] public Guid Id { get; set; } = Guid.NewGuid();
    [JsonPropertyName("name")] public string Name { get; set; } = "";
    [JsonPropertyName("scheme")] public string Scheme { get; set; } = "socks5"; // socks5 | http
    [JsonPropertyName("host")] public string Host { get; set; } = "";
    [JsonPropertyName("port")] public int Port { get; set; } = 1080;
    [JsonPropertyName("user")] public string User { get; set; } = "";
    [JsonPropertyName("pass")] public string Pass { get; set; } = "";
    [JsonPropertyName("lastTest")] public string LastTest { get; set; } = "";
    [JsonPropertyName("alive")] public bool? Alive { get; set; }
    [JsonPropertyName("country")] public string Country { get; set; } = "";

    [JsonIgnore] public string UpstreamUrl
    {
        get
        {
            var auth = string.IsNullOrEmpty(User) ? "" : $"{User}:{Pass}@";
            return $"{Scheme}://{auth}{Host}:{Port}";
        }
    }
    [JsonIgnore] public string Display => $"{Host}:{Port}";
}

public class ProgramConfig
{
    [JsonPropertyName("id")] public Guid Id { get; set; } = Guid.NewGuid();
    [JsonPropertyName("name")] public string Name { get; set; } = "";
    [JsonPropertyName("localPort")] public int LocalPort { get; set; } = 8848;
    [JsonPropertyName("proxyId")] public Guid? ProxyId { get; set; }
    [JsonPropertyName("appPath")] public string AppPath { get; set; } = "";
    [JsonPropertyName("launchArgs")] public string LaunchArgs { get; set; } = "--proxy-server=http://127.0.0.1:{port}";
    [JsonPropertyName("autoFailover")] public bool AutoFailover { get; set; } = true;
    [JsonPropertyName("routeMode")] public string RouteMode { get; set; } = "all"; // all | domains
    [JsonPropertyName("domains")] public List<string> Domains { get; set; } = new();
    [JsonPropertyName("separateProfile")] public bool SeparateProfile { get; set; } = true;
    [JsonPropertyName("noProxyEnv")] public bool NoProxyEnv { get; set; } = false;
    [JsonPropertyName("running")] public bool Running { get; set; } = false; // рантайм-статус
}

public class AppSettings
{
    [JsonPropertyName("healthIntervalSec")] public int HealthIntervalSec { get; set; } = 60; // как часто проверять прокси
    [JsonPropertyName("failThreshold")] public int FailThreshold { get; set; } = 2;          // неудач подряд до переключения
    [JsonPropertyName("autoRestartGost")] public bool AutoRestartGost { get; set; } = true;  // ретраи моста
    [JsonPropertyName("gostMaxRetries")] public int GostMaxRetries { get; set; } = 3;        // максимум ретраев
}

public class AppConfig
{
    [JsonPropertyName("proxies")] public List<ProxyConfig> Proxies { get; set; } = new();
    [JsonPropertyName("programs")] public List<ProgramConfig> Programs { get; set; } = new();
    [JsonPropertyName("settings")] public AppSettings? Settings { get; set; } // optional — совместимость со старыми конфигами
}

// —— Менеджер мостов ——

public class BridgeManager
{
    public static BridgeManager Shared { get; } = new();

    public List<ProxyConfig> Proxies { get; private set; } = new();
    public List<ProgramConfig> Programs { get; private set; } = new();

    readonly System.Collections.Concurrent.ConcurrentDictionary<Guid, Process> procs = new();
    readonly System.Collections.Concurrent.ConcurrentDictionary<Guid, int> failCounts = new();
    readonly System.Collections.Concurrent.ConcurrentDictionary<Guid, bool> aliveState = new();
    readonly System.Collections.Concurrent.ConcurrentDictionary<Guid, bool> desired = new();   // мост должен работать
    readonly System.Collections.Concurrent.ConcurrentDictionary<Guid, int> gostRetries = new();
    readonly System.Collections.Concurrent.ConcurrentDictionary<Guid, Guid> lastFailoverFor = new(); // программа → прокси, с которого уже переключались
    readonly System.Collections.Concurrent.ConcurrentDictionary<Guid, DateTime> lastFailoverAt = new(); // анти-пинг-понг прокси
    readonly HashSet<Guid> adoptedIds = new();         // мосты от прошлых запусков приложения
    readonly HashSet<Guid> wasRunningAtLoad = new();   // мосты, включённые до перезапуска приложения
    bool initDone;                                     // события не шлём, пока синглтон не доинициализирован
    bool isChecking;
    System.Threading.Timer? healthTimer;
    readonly object logLock = new();
    readonly List<string> logs = new();

    public AppSettings Settings { get; private set; } = new();

    public string DataDir => Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "ProxyBridge");
    string ConfigPath => Path.Combine(DataDir, "config.json");
    public string GostPath => File.Exists(Path.Combine(DataDir, "gost.exe"))
        ? Path.Combine(DataDir, "gost.exe") : "gost";

    public event Action? BridgeStateChanged;
    public event Action<string>? LogAdded;
    public event Action? TestsChanged;

    BridgeManager()
    {
        try { Directory.CreateDirectory(DataDir); } catch { }
        Load();
        healthTimer = new System.Threading.Timer(_ => SafeCheckAll(), null, TimeSpan.FromSeconds(3), TimeSpan.FromSeconds(Settings.HealthIntervalSec));
        AppendLog("AIVA Proxy Bridge запущен. Мосты продолжают работать, даже если закрыть окно.");
        AppendLog($"Автопроверка прокси каждые {Settings.HealthIntervalSec} сек; упавший прокси у программ с авто-переключением заменяется на другой рабочий. Ретраи моста: {(Settings.AutoRestartGost ? $"до {Settings.GostMaxRetries}" : "выключены")}.");
        AdoptRunningGosts();
        // мосты, включённые до перезапуска приложения, поднимаем заново (если gost не выжил)
        foreach (var prog in Programs.Where(g => wasRunningAtLoad.Contains(g.Id)
            && !adoptedIds.Contains(g.Id) && !procs.ContainsKey(g.Id)).ToList())
        {
            AppendLog($"↻ «{prog.Name}»: мост был включён — поднимаю после перезапуска приложения.");
            Task.Run(() => StartBridgeCore(prog.Id));
        }
        initDone = true;
    }

    // —— подбор мостов от прошлых запусков (gost живут дольше приложения) ——

    void AdoptRunningGosts()
    {
        foreach (var prog in Programs.ToList())
        {
            var pid = PidListening(prog.LocalPort);
            if (pid == null) continue;
            var pname = ProcessName(pid).ToLowerInvariant();
            if (!pname.Contains("gost"))
            {
                AppendLog($"⚠️ Порт {prog.LocalPort} занят чужим процессом (pid {pid}), не gost — мост «{prog.Name}» не запустить.");
                continue;
            }
            adoptedIds.Add(prog.Id);
            desired[prog.Id] = true;
            prog.Running = true;
            AppendLog($"Принят работающий мост «{prog.Name}»: 127.0.0.1:{prog.LocalPort} (запущен раньше, gost pid {pid})");
        }
        if (adoptedIds.Count > 0) BridgeStateChanged?.Invoke();
    }

    public static string? PidListening(int port)
    {
        try
        {
            var psi = new ProcessStartInfo("netstat", "-ano -p tcp")
            {
                UseShellExecute = false,
                RedirectStandardOutput = true,
                CreateNoWindow = true,
            };
            using var p = Process.Start(psi);
            if (p == null) return null;
            var output = p.StandardOutput.ReadToEnd();
            p.WaitForExit(10000);
            foreach (var line in output.Split('\n'))
            {
                if (!line.Contains("LISTENING")) continue;
                var parts = line.Split(' ', StringSplitOptions.RemoveEmptyEntries);
                // TCP  127.0.0.1:8849  0.0.0.0:0  LISTENING  1234
                if (parts.Length >= 5 && parts[1].EndsWith($":{port}"))
                    return parts[4];
            }
        }
        catch { }
        return null;
    }

    public static string ProcessName(string pid)
    {
        try
        {
            var psi = new ProcessStartInfo("tasklist", $"/FI \"PID eq {pid}\" /FO CSV /NH")
            {
                UseShellExecute = false,
                RedirectStandardOutput = true,
                CreateNoWindow = true,
            };
            using var p = Process.Start(psi);
            if (p == null) return "";
            var output = p.StandardOutput.ReadToEnd();
            p.WaitForExit(10000);
            var first = output.Split('\n').FirstOrDefault(l => l.Contains('"'));
            return first?.Split(',')[0].Trim('"') ?? "";
        }
        catch { return ""; }
    }

    static void KillPid(string pid)
    {
        try
        {
            var psi = new ProcessStartInfo("taskkill", $"/PID {pid} /F")
            {
                UseShellExecute = false,
                CreateNoWindow = true,
            };
            Process.Start(psi)?.WaitForExit(5000);
        }
        catch { }
    }

    // —— настройки ——

    public void UpdateSettings(AppSettings s)
    {
        Settings = s;
        Save();
        healthTimer?.Change(TimeSpan.FromSeconds(3), TimeSpan.FromSeconds(s.HealthIntervalSec));
        AppendLog($"⚙️ Настройки: проверка каждые {s.HealthIntervalSec} сек · переключение после {s.FailThreshold} неудач · ретраи моста {(s.AutoRestartGost ? $"до {s.GostMaxRetries}" : "выключены")}");
    }

    // —— журнал ——

    public IReadOnlyList<string> Logs { get { lock (logLock) return logs.ToList(); } }

    void AppendLog(string s)
    {
        var line = s.Trim();
        if (line.Length == 0) return;
        lock (logLock)
        {
            logs.Add(line);
            if (logs.Count > 500) logs.RemoveRange(0, 200);
        }
        try { LogAdded?.Invoke(line); } catch { }
    }

    // —— сохранение ——

    public void Save()
    {
        try
        {
            var cfg = new AppConfig { Proxies = Proxies, Programs = Programs, Settings = Settings };
            File.WriteAllText(ConfigPath, JsonSerializer.Serialize(cfg, new JsonSerializerOptions { WriteIndented = true }));
        }
        catch (Exception ex) { AppendLog("Ошибка сохранения настроек: " + ex.Message); }
    }

    void Load()
    {
        try
        {
            if (File.Exists(ConfigPath))
            {
                var cfg = JsonSerializer.Deserialize<AppConfig>(File.ReadAllText(ConfigPath));
                if (cfg != null)
                {
                    Proxies = cfg.Proxies ?? new();
                    Programs = cfg.Programs ?? new();
                    if (cfg.Settings != null) Settings = cfg.Settings;
                    foreach (var g in Programs.Where(g => g.Running)) wasRunningAtLoad.Add(g.Id);
                    foreach (var p in Programs) p.Running = false;
                }
            }
        }
        catch (Exception ex) { AppendLog("Ошибка чтения настроек: " + ex.Message); }
    }

    // —— правки прокси ——

    public void UpsertProxy(ProxyConfig p)
    {
        var i = Proxies.FindIndex(x => x.Id == p.Id);
        if (i >= 0) Proxies[i] = p; else Proxies.Add(p);
        Save();
    }

    public void DeleteProxy(ProxyConfig p)
    {
        Proxies.RemoveAll(x => x.Id == p.Id);
        foreach (var g in Programs) if (g.ProxyId == p.Id) g.ProxyId = null;
        Save();
    }

    // —— правки программ ——

    public void UpsertProgram(ProgramConfig g)
    {
        var i = Programs.FindIndex(x => x.Id == g.Id);
        if (i >= 0)
        {
            Programs[i] = g;
            if (!procs.ContainsKey(g.Id) && !adoptedIds.Contains(g.Id)) Programs[i].Running = false;
        }
        else Programs.Add(g);
        if (g.RouteMode == "domains") WritePacFile(g);
        Save();
        BridgeStateChanged?.Invoke();
    }

    public void DeleteProgram(ProgramConfig g)
    {
        desired[g.Id] = false;
        gostRetries[g.Id] = 0;
        if (procs.TryRemove(g.Id, out var proc)) { try { proc.Kill(); } catch { } }
        Programs.RemoveAll(x => x.Id == g.Id);
        Save();
        BridgeStateChanged?.Invoke();
    }

    // —— автопроверка и failover ——

    void SafeCheckAll()
    {
        try { CheckAll(); } catch { }
    }

    public void CheckAll()
    {
        if (isChecking) return;
        isChecking = true;
        foreach (var p in Proxies.ToList()) TestProxy(p);
        Task.Run(async () => { await Task.Delay(20000); isChecking = false; });
    }

    void HandleCheckResult(Guid id, bool alive, string display)
    {
        aliveState.TryGetValue(id, out var wasAlive);
        if (alive)
        {
            failCounts[id] = 0;
            if (wasAlive == false) AppendLog($"Прокси {display} снова работает.");
        }
        else
        {
            failCounts.TryGetValue(id, out var n);
            failCounts[id] = n + 1;
            // >= а не ==: чтобы программы, добавленные ПОСЛЕ смерти прокси, тоже переключались
            if (n + 1 >= Settings.FailThreshold) FailoverFrom(id);
        }
        aliveState[id] = alive;
    }

    void FailoverFrom(Guid deadId)
    {
        var dead = Proxies.FirstOrDefault(x => x.Id == deadId);
        if (dead == null) return;
        var targets = Programs.Where(g => g.AutoFailover && g.ProxyId == deadId).ToList();
        if (targets.Count == 0) { AppendLog($"Прокси {dead.Display} не отвечает."); return; }
        var repl = Proxies.FirstOrDefault(x => x.Id != deadId && x.Alive == true);
        if (repl == null)
        {
            AppendLog($"⚠️ Прокси {dead.Display} не отвечает, а рабочих запасных нет.");
            if (Settings.AutoRestartGost)
            {
                foreach (var prog in targets)
                {
                    if (!procs.ContainsKey(prog.Id)) continue;
                    gostRetries.TryGetValue(prog.Id, out var n);
                    n += 1;
                    if (n <= Settings.GostMaxRetries)
                    {
                        gostRetries[prog.Id] = n;
                        AppendLog($"↻ «{prog.Name}»: ретрай {n}/{Settings.GostMaxRetries} — перезапуск моста на том же прокси");
                        RestartBridge(prog.Id);
                    }
                }
            }
            return;
        }
        foreach (var prog in targets)
        {
            // анти-пинг-понг: одной программе — не чаще раза в 3 минуты
            if (lastFailoverAt.TryGetValue(prog.Id, out var at) && (DateTime.UtcNow - at).TotalSeconds < 180) continue;
            // и не переключаем повторно с того же мёртвого прокси
            if (lastFailoverFor.TryGetValue(prog.Id, out var lastFor) && lastFor == deadId) continue;
            lastFailoverFor[prog.Id] = deadId;
            lastFailoverAt[prog.Id] = DateTime.UtcNow;
            var i = Programs.FindIndex(x => x.Id == prog.Id);
            if (i >= 0) Programs[i].ProxyId = repl.Id;
            Save();
            if (procs.ContainsKey(prog.Id) || adoptedIds.Contains(prog.Id))
            {
                RestartBridge(prog.Id);
                var cc = string.IsNullOrEmpty(repl.Country) ? "" : $" ({repl.Country})";
                AppendLog($"🔀 «{prog.Name}»: {dead.Display} не отвечает → мост переключён на {repl.Display}{cc}");
            }
            else AppendLog($"«{prog.Name}»: {dead.Display} не отвечает → выбран {repl.Display} (мост ещё не запущен)");
        }
    }

    // —— проверка прокси через curl (встроен в Windows 10+) ——

    public void TestProxy(ProxyConfig proxy)
    {
        SetTest(proxy.Id, "проверяю…", null, keepCountry: true);
        TestsChanged?.Invoke();
        Task.Run(() =>
        {
            var t0 = DateTime.UtcNow;
            var ip = Curl(proxy, "https://api.ipify.org", 10);
            var ok = !string.IsNullOrEmpty(ip) && ip.Contains(".");
            string? cc = null;
            if (ok)
            {
                var raw = Curl(proxy, "http://ip-api.com/json/?fields=countryCode", 8);
                try { cc = JsonDocument.Parse(raw!).RootElement.GetProperty("countryCode").GetString(); } catch { }
            }
            var ms = (int)(DateTime.UtcNow - t0).TotalMilliseconds;
            var alive = ok;
            var display = proxy.Display;
            BeginUi(() =>
            {
                if (alive)
                {
                    SetTest(proxy.Id, $"{ip} · {ms} мс", true, cc, keepCountry: false);
                    AppendLog($"Проверка {display}: OK, выходной IP {ip}{(cc != null ? $" ({cc})" : "")}, {ms} мс");
                    HandleCheckResult(proxy.Id, true, display);
                }
                else
                {
                    SetTest(proxy.Id, "не отвечает", false, null, keepCountry: true);
                    AppendLog($"Проверка {display}: не отвечает");
                    HandleCheckResult(proxy.Id, false, display);
                }
                TestsChanged?.Invoke();
            });
        });
    }

    void BeginUi(Action a)
    {
        var f = MainForm.Instance;
        if (f != null && f.IsHandleCreated) f.BeginInvoke(a); else a();
    }

    string? Curl(ProxyConfig proxy, string url, int timeoutSec)
    {
        try
        {
            var scheme = proxy.Scheme == "socks5" ? "socks5h" : "http";
            var proxyArg = scheme + proxy.UpstreamUrl.Substring(proxy.Scheme.Length);
            var psi = new ProcessStartInfo("curl",
                $"-s --max-time {timeoutSec} -x \"{proxyArg}\" \"{url}\"")
            {
                UseShellExecute = false,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                CreateNoWindow = true,
            };
            using var p = Process.Start(psi);
            if (p == null) return null;
            var output = p.StandardOutput.ReadToEnd();
            p.WaitForExit(Math.Max(15000, timeoutSec * 1000 + 5000));
            return p.ExitCode == 0 ? output.Trim() : null;
        }
        catch { return null; }
    }

    void SetTest(Guid id, string s, bool? ok, string? country = null, bool keepCountry = false)
    {
        var p = Proxies.FirstOrDefault(x => x.Id == id);
        if (p == null) return;
        p.LastTest = s;
        p.Alive = ok;
        if (!keepCountry) p.Country = country ?? "";
        else if (country != null) p.Country = country;
    }

    // —— мосты (gost) ——

    public bool IsRunning(Guid programId) => procs.ContainsKey(programId);

    public void ToggleBridge(ProgramConfig prog)
    {
        if (procs.ContainsKey(prog.Id)) StopBridge(prog); else StartBridge(prog);
    }

    public void StartBridge(ProgramConfig prog)
    {
        var id = prog.Id;
        // блокирующая работа — не на UI-потоке
        Task.Run(() => StartBridgeCore(id));
    }

    void StartBridgeCore(Guid id)
    {
        if (procs.ContainsKey(id)) return;
        var prog = Programs.FirstOrDefault(x => x.Id == id);
        if (prog == null) return;
        // порт занят? если это старый gost — прибиваем и занимаем порт
        var busyPid = PidListening(prog.LocalPort);
        if (busyPid != null)
        {
            var pname = ProcessName(busyPid).ToLowerInvariant();
            if (pname.Contains("gost"))
            {
                AppendLog($"Порт {prog.LocalPort} занят старым gost (pid {busyPid}) — перезапускаю мост на нём.");
                KillPid(busyPid);
                Task.Delay(600).Wait();
                adoptedIds.Remove(prog.Id);
            }
            else
            {
                AppendLog($"✖ Порт {prog.LocalPort} занят другим приложением (pid {busyPid}) — выбери другой порт.");
                return;
            }
        }
        if (procs.ContainsKey(id)) return; // пока чистили порт, мог стартовать повторно
        var proxy = Proxies.FirstOrDefault(x => x.Id == prog.ProxyId);
        if (proxy == null) { AppendLog($"«{prog.Name}»: не выбран прокси — мост не запущен."); return; }
        var psi = new ProcessStartInfo(GostPath, $"-L http://127.0.0.1:{prog.LocalPort} -F \"{proxy.UpstreamUrl}\"")
        {
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
        };
        var p = new Process { StartInfo = psi, EnableRaisingEvents = true };
        var port = prog.LocalPort;
        p.OutputDataReceived += (s, e) => { if (!string.IsNullOrWhiteSpace(e.Data)) AppendLog(e.Data); };
        p.ErrorDataReceived += (s, e) => { if (!string.IsNullOrWhiteSpace(e.Data)) AppendLog(e.Data); };
        p.Exited += (s, e) => BeginUi(() =>
        {
            procs.TryRemove(id, out _);
            SetRunning(id, false);
            AppendLog($"Мост остановлен: 127.0.0.1:{port}");
            // ретрай: мост должен работать, но gost умер сам (обрыв, сбой)
            if (!desired.TryGetValue(id, out var want) || !want) { try { p.Dispose(); } catch { } return; }
            var maxRetries = Settings.AutoRestartGost ? Settings.GostMaxRetries : 0;
            gostRetries.TryGetValue(id, out var n);
            n += 1;
            if (n <= maxRetries)
            {
                gostRetries[id] = n;
                AppendLog($"↻ «{prog.Name}»: ретрай моста {n}/{maxRetries} через 3 сек");
                Task.Run(async () =>
                {
                    await Task.Delay(3000);
                    BeginUi(() =>
                    {
                        if (desired.TryGetValue(id, out var want2) && want2 && !procs.ContainsKey(id))
                        {
                            var prog2 = Programs.FirstOrDefault(x => x.Id == id);
                            if (prog2 != null) StartBridge(prog2);
                        }
                    });
                });
            }
            else if (maxRetries > 0)
            {
                AppendLog($"✖ «{prog.Name}»: ретраи моста исчерпаны ({maxRetries}). Включи снова кнопкой Старт.");
            }
            try { p.Dispose(); } catch { }
        });
        try
        {
            p.Start();
            p.BeginOutputReadLine();
            p.BeginErrorReadLine();
            procs[id] = p;
            SetRunning(id, true);
            desired[id] = true;
            gostRetries[id] = 0;
            // мост проработал стабильно полторы минуты — счётчик ретраев сбрасывается
            Task.Run(async () =>
            {
                await Task.Delay(90000);
                BeginUi(() =>
                {
                    if (procs.ContainsKey(id) && desired.TryGetValue(id, out var want3) && want3)
                        gostRetries[id] = 0;
                });
            });
            AppendLog($"Мост запущен: 127.0.0.1:{port} → {proxy.Scheme}://{proxy.Display} («{prog.Name}»)");
        }
        catch (Exception ex)
        {
            AppendLog($"Ошибка запуска gost: {ex.Message}");
            AppendLog($"Положи gost.exe в папку {DataDir} (см. README).");
        }
    }

    public void StopBridge(ProgramConfig prog)
    {
        desired[prog.Id] = false;
        gostRetries[prog.Id] = 0;
        if (procs.TryGetValue(prog.Id, out var p)) { try { p.Kill(); } catch { } }
        else if (adoptedIds.Contains(prog.Id))
        {
            // мост от прошлого запуска приложения — останавливаем по порту (в фоне)
            var id = prog.Id;
            var port = prog.LocalPort;
            var name = prog.Name;
            Task.Run(() =>
            {
                var pid = PidListening(port);
                if (pid != null) KillPid(pid);
                BeginUi(() =>
                {
                    adoptedIds.Remove(id);
                    AppendLog($"Мост «{name}» остановлен (был запущен раньше).");
                    SetRunning(id, false);
                });
            });
        }
    }

    /// Смена прокси на работающем мосту — перезапуск gost на том же порту
    public void RestartBridge(Guid id)
    {
        if (procs.TryGetValue(id, out var p))
        {
            try { p.Kill(); } catch { }
        }
        else if (adoptedIds.Contains(id))
        {
            // подхваченный мост — убиваем gost по порту (в фоне, netstat/taskkill блокируют)
            var prog = Programs.FirstOrDefault(x => x.Id == id);
            if (prog != null)
            {
                var port = prog.LocalPort;
                Task.Run(() =>
                {
                    var pid = PidListening(port);
                    if (pid != null) KillPid(pid);
                    adoptedIds.Remove(id);
                });
            }
        }
        Task.Run(async () =>
        {
            await Task.Delay(600);
            BeginUi(() =>
            {
                if (!procs.ContainsKey(id))
                {
                    var prog = Programs.FirstOrDefault(x => x.Id == id);
                    if (prog != null) StartBridge(prog);
                }
            });
        });
    }

    void SetRunning(Guid id, bool v)
    {
        var i = Programs.FindIndex(x => x.Id == id);
        if (i >= 0) Programs[i].Running = v;
        if (initDone) BridgeStateChanged?.Invoke();
    }

    // —— запуск приложения через мост ——

    public void LaunchProgram(ProgramConfig prog)
    {
        if (!procs.ContainsKey(prog.Id) && !adoptedIds.Contains(prog.Id))
        {
            AppendLog($"«{prog.Name}»: мост не был запущен — включаю мост и запускаю приложение.");
            StartBridge(prog);
            Task.Run(async () =>
            {
                await Task.Delay(2500);
                BeginUi(() =>
                {
                    var fresh = Programs.FirstOrDefault(x => x.Id == prog.Id);
                    if (fresh != null) LaunchAppNow(fresh);
                });
            });
            return;
        }
        LaunchAppNow(prog);
    }

    void LaunchAppNow(ProgramConfig prog)
    {
        if (string.IsNullOrWhiteSpace(prog.AppPath) || !File.Exists(prog.AppPath))
        {
            AppendLog($"«{prog.Name}»: не найдено приложение «{prog.AppPath}».");
            return;
        }
        var bridge = $"http://127.0.0.1:{prog.LocalPort}";
        if (prog.NoProxyEnv)
        {
            AppendLog($"«{prog.Name}»: прямой запуск без прокси-переменных (приложение работает из РФ напрямую).");
            var psiClean = new ProcessStartInfo(prog.AppPath) { UseShellExecute = false };
            try { Process.Start(psiClean); } catch (Exception ex) { AppendLog($"Ошибка запуска «{prog.Name}»: {ex.Message}"); }
            return;
        }
        var argsStr = prog.LaunchArgs.Replace("{port}", prog.LocalPort.ToString());
        if (prog.RouteMode == "domains")
        {
            // только сайты из списка: PAC-файл вместо --proxy-server (работает в Chromium-приложениях)
            WritePacFile(prog);
            var parts = argsStr.Split(' ').Where(a => !a.Contains("--proxy-server")).ToList();
            parts.Add($"--proxy-pac-url=file:///{PacPath(prog).Replace('\\', '/')}");
            argsStr = string.Join(" ", parts);
        }
        if (prog.SeparateProfile)
        {
            // отдельный профиль: иначе уже запущенный Chrome/Electron перехватит запуск
            var profileDir = Path.Combine(DataDir, "profiles", $"port-{prog.LocalPort}");
            try { Directory.CreateDirectory(profileDir); } catch { }
            argsStr += $" --user-data-dir=\"{profileDir}\" --no-first-run --no-default-browser-check";
        }
        var psi = new ProcessStartInfo(prog.AppPath)
        {
            UseShellExecute = false,
            Arguments = argsStr,
        };
        // ALL_PROXY не ставим: ломает локальную связь UI↔сервер у CLI/GUI-приложений
        foreach (var k in new[] { "HTTP_PROXY", "HTTPS_PROXY", "http_proxy", "https_proxy" })
            psi.EnvironmentVariables[k] = bridge;
        psi.EnvironmentVariables["NO_PROXY"] = "localhost,127.0.0.1,::1,opencode.ai,*.opencode.ai,api.opencode.ai";
        try
        {
            Process.Start(psi);
            AppendLog($"Запущено приложение «{prog.Name}» через мост {bridge}.");
        }
        catch (Exception ex) { AppendLog($"Ошибка запуска «{prog.Name}»: {ex.Message}"); }
    }

    // —— PAC — режим «только сайты из списка» ——

    string PacPath(ProgramConfig prog) => Path.Combine(DataDir, $"pac-{prog.LocalPort}.pac");

    void WritePacFile(ProgramConfig prog)
    {
        var domains = prog.Domains
            .Select(d =>
            {
                var s = d.ToLowerInvariant().Trim();
                foreach (var pref in new[] { "http://", "https://", "*.", "www.", "/" }) s = s.Replace(pref, "");
                return s.Replace("*", "");
            })
            .Where(d => d.Length > 0)
            .ToList();
        var js = new StringBuilder();
        js.AppendLine("function FindProxyForURL(url, host) {");
        js.AppendLine($"  var bridge = \"PROXY 127.0.0.1:{prog.LocalPort}\";");
        foreach (var d in domains)
            js.AppendLine($"  if (host === \"{d}\" || shExpMatch(host, \"*.{d}\")) return bridge;");
        js.AppendLine("  return \"DIRECT\";");
        js.AppendLine("}");
        try { File.WriteAllText(PacPath(prog), js.ToString()); }
        catch (Exception ex) { AppendLog("Ошибка записи PAC: " + ex.Message); }
    }

    public void CopyBridgeAddress(ProgramConfig prog)
    {
        try
        {
            Clipboard.SetText($"http://127.0.0.1:{prog.LocalPort}");
            AppendLog($"Адрес моста «{prog.Name}» скопирован.");
        }
        catch { }
    }
}

// —— известные приложения (пресеты) ——

public class KnownApp
{
    public string Name;
    public string Path;
    public string Args;
}

public static class KnownApps
{
    static readonly string LocalAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
    static readonly string UserProfile = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);

    /// Известные AI-приложения и браузеры; тап по чипу подставляет имя, путь и аргументы.
    /// OpenCode — CLI: на Windows запускается с видимым окном консоли и переменными окружения.
    static readonly (string name, string path, string args)[] all =
    {
        ("ChatGPT", Path.Combine(LocalAppData, "Programs", "ChatGPT", "ChatGPT.exe"),
            "--proxy-server=http://127.0.0.1:{port}"),
        ("Claude", Path.Combine(LocalAppData, "AnthropicClaude", "claude.exe"),
            "--proxy-server=http://127.0.0.1:{port}"),
        ("OpenCode", Path.Combine(UserProfile, ".opencode", "bin", "opencode.exe"), ""),
        ("Chrome", @"C:\Program Files\Google\Chrome\Application\chrome.exe",
            "--proxy-server=http://127.0.0.1:{port}"),
        ("Edge", @"C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe",
            "--proxy-server=http://127.0.0.1:{port}"),
        ("Antigravity", Path.Combine(LocalAppData, "Programs", "Antigravity", "Antigravity.exe"),
            "--proxy-server=http://127.0.0.1:{port}"),
    };

    public static List<KnownApp> Detected()
    {
        var list = new List<KnownApp>();
        foreach (var (name, path, args) in all)
        {
            if (File.Exists(path)) list.Add(new KnownApp { Name = name, Path = path, Args = args });
        }
        return list;
    }
}

// —— проверка обновлений ——

public static class Updater
{
    public const string RepoOwner = "PuginDmia";
    public const string RepoName = "aiva-proxy-bridge";
    public static string ReleasesUrl => $"https://github.com/{RepoOwner}/{RepoName}/releases/latest";

    /// Возвращает тег последнего релиза или null при ошибке сети
    public static string? LatestTag()
    {
        try
        {
            using var http = new HttpClient();
            http.Timeout = TimeSpan.FromSeconds(12);
            http.DefaultRequestHeaders.Add("User-Agent", "AIVAProxyBridge");
            using var doc = JsonDocument.Parse(
                http.GetStringAsync($"https://api.github.com/repos/{RepoOwner}/{RepoName}/releases/latest").Result);
            return doc.RootElement.GetProperty("tag_name").GetString();
        }
        catch { return null; }
    }

    public static bool IsNewer(string a, string b)
    {
        var av = a.TrimStart('v').Split('.').Select(s => int.TryParse(s, out var n) ? n : 0).ToArray();
        var bv = b.TrimStart('v').Split('.').Select(s => int.TryParse(s, out var n) ? n : 0).ToArray();
        for (var i = 0; i < Math.Max(av.Length, bv.Length); i++)
        {
            var x = i < av.Length ? av[i] : 0;
            var y = i < bv.Length ? bv[i] : 0;
            if (x != y) return x > y;
        }
        return false;
    }

    public static string CurrentVersion =>
        System.Reflection.Assembly.GetExecutingAssembly().GetName().Version?.ToString(3) ?? "1.0";
}
