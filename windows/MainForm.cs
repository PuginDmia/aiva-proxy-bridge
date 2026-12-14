using System.Text;

namespace AIVAProxyBridge;

public class MainForm : Form
{
    public static MainForm? Instance;

    readonly BridgeManager m = BridgeManager.Shared;

    ListView lvProxies = null!;
    ListView lvPrograms = null!;
    TextBox txtLog = null!;
    Label lblGost = null!;
    Button btnProxyTest = null!, btnProxyEdit = null!, btnProxyDelete = null!;
    Button btnProgLaunch = null!, btnProgCopy = null!, btnProgEdit = null!, btnProgDelete = null!;
    bool _suppressCheck;
    Label lblProgStatus = null!;

    public MainForm()
    {
        Instance = this;
        Text = "AIVA Proxy Bridge";
        StartPosition = FormStartPosition.CenterScreen;
        Size = new Size(1040, 680);
        MinimumSize = new Size(940, 580);
        Font = new Font("Segoe UI", 9.5f);
        Icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath);

        BuildUi();
        FillLogs();
        RefreshProxies();
        RefreshPrograms();

        m.LogAdded += s => { if (IsHandleCreated) BeginInvoke(() => AppendLog(s)); };
        m.BridgeStateChanged += () => { if (IsHandleCreated) BeginInvoke(RefreshPrograms); };
        m.TestsChanged += () => { if (IsHandleCreated) BeginInvoke(RefreshProxies); };
        FormClosed += (s, e) => { if (Instance == this) Instance = null; };
    }

    void BuildUi()
    {
        // —— левая панель: прокси ——
        var left = new Panel { Dock = DockStyle.Left, Width = 430, Padding = new Padding(12, 10, 8, 8) };
        var lpHead = new FlowLayoutPanel { Dock = DockStyle.Top, Height = 40, WrapContents = false };
        var lblProxies = new Label { Text = "Прокси", AutoSize = true, Font = new Font("Segoe UI", 12f, FontStyle.Bold), Margin = new Padding(0, 6, 8, 0) };
        btnProxyTest = Btn("⚡ Проверить все", (s, e) => m.CheckAll());
        var btnProxyAdd = Btn("+ Добавить", (s, e) => EditProxy(null));
        lpHead.Controls.AddRange(new Control[] { lblProxies, btnProxyTest, btnProxyAdd });

        lvProxies = new ListView
        {
            Dock = DockStyle.Fill,
            View = View.Details,
            FullRowSelect = true,
            HideSelection = false,
            MultiSelect = false,
        };
        lvProxies.Columns.Add("Прокси", 130);
        lvProxies.Columns.Add("Адрес", 150);
        lvProxies.Columns.Add("Статус", 128);
        lvProxies.DoubleClick += (s, e) => EditSelectedProxy();
        lvProxies.SelectedIndexChanged += (s, e) => UpdateProxyButtons();

        var lpBtns = new FlowLayoutPanel { Dock = DockStyle.Bottom, Height = 40, WrapContents = false };
        var btnProxyCheck = Btn("↻ Проверить", (s, e) => WithSelectedProxy(p => m.TestProxy(p)));
        btnProxyEdit = Btn("✎ Изменить", (s, e) => EditSelectedProxy());
        btnProxyDelete = Btn("🗑 Удалить", (s, e) => DeleteSelectedProxy());
        lpBtns.Controls.AddRange(new Control[] { btnProxyCheck, btnProxyEdit, btnProxyDelete });

        left.Controls.Add(lvProxies);
        left.Controls.Add(lpBtns);
        left.Controls.Add(lpHead);

        // —— правая панель: программы ——
        var right = new Panel { Dock = DockStyle.Fill, Padding = new Padding(8, 10, 12, 8) };
        var rpHead = new Panel { Dock = DockStyle.Top, Height = 40 };
        var lblPrograms = new Label
        {
            Text = "Программы",
            AutoSize = true,
            Font = new Font("Segoe UI", 12f, FontStyle.Bold),
            Location = new Point(0, 6),
        };
        var lblHint = new Label
        {
            Text = "мост = локальный порт, который смотрит на выбранный прокси",
            AutoSize = true,
            ForeColor = Color.DimGray,
            Location = new Point(110, 10),
        };
        var btnProgAdd = Btn("+ Добавить", (s, e) => EditProgram(null));
        btnProgAdd.Location = new Point(rpHead.Width - 100, 4);
        btnProgAdd.Anchor = AnchorStyles.Top | AnchorStyles.Right;
        rpHead.Controls.AddRange(new Control[] { lblPrograms, lblHint, btnProgAdd });

        lvPrograms = new ListView
        {
            Dock = DockStyle.Fill,
            View = View.Details,
            FullRowSelect = true,
            HideSelection = false,
            MultiSelect = false,
            CheckBoxes = true,
        };
        lvPrograms.Columns.Add("", 34);
        lvPrograms.Columns.Add("Программа", 140);
        lvPrograms.Columns.Add("Мост", 140);
        lvPrograms.Columns.Add("Прокси", 150);
        lvPrograms.Columns.Add("Статус", 110);
        lvPrograms.ItemChecked += (s, e) =>
        {
            if (_suppressCheck) return;
            if (e.Item?.Tag is Guid id)
            {
                var prog = m.Programs.FirstOrDefault(x => x.Id == id);
                if (prog != null && prog.Running != e.Item.Checked) m.ToggleBridge(prog);
            }
        };
        lvPrograms.DoubleClick += (s, e) => EditSelectedProgram();
        lvPrograms.SelectedIndexChanged += (s, e) => UpdateProgramButtons();

        lblProgStatus = new Label { Dock = DockStyle.Top, Height = 22, ForeColor = Color.DimGray, Padding = new Padding(2, 4, 0, 0) };

        var rpBtns = new FlowLayoutPanel { Dock = DockStyle.Bottom, Height = 40, WrapContents = false };
        btnProgLaunch = Btn("▶ Приложение", (s, e) => WithSelectedProgram(p => m.LaunchProgram(p)));
        btnProgCopy = Btn("⧉ Адрес моста", (s, e) => WithSelectedProgram(p => m.CopyBridgeAddress(p)));
        btnProgEdit = Btn("✎ Изменить", (s, e) => EditSelectedProgram());
        btnProgDelete = Btn("🗑 Удалить", (s, e) => DeleteSelectedProgram());
        rpBtns.Controls.AddRange(new Control[] { btnProgLaunch, btnProgCopy, btnProgEdit, btnProgDelete });

        right.Controls.Add(lvPrograms);
        right.Controls.Add(lblProgStatus);
        right.Controls.Add(rpBtns);
        right.Controls.Add(rpHead);

        // —— журнал ——
        var logPanel = new Panel { Dock = DockStyle.Bottom, Height = 175, Padding = new Padding(12, 6, 12, 8) };
        var logHead = new FlowLayoutPanel { Dock = DockStyle.Top, Height = 30, WrapContents = false };
        var lblLog = new Label { Text = "Журнал", AutoSize = true, Font = new Font("Segoe UI", 10f, FontStyle.Bold), Margin = new Padding(0, 6, 8, 0) };
        var btnSettings = new Button { Text = "⚙ Настройки", AutoSize = true, Margin = new Padding(2, 2, 8, 2) };
        btnSettings.Click += (s, e) =>
        {
            using var f = new SettingsForm();
            f.ShowDialog(this);
        };
        lblGost = new Label { Text = "", AutoSize = true, ForeColor = Color.DimGray, Margin = new Padding(2, 8, 0, 0) };
        logHead.Controls.AddRange(new Control[] { lblLog, btnSettings, lblGost });
        txtLog = new TextBox
        {
            Dock = DockStyle.Fill,
            Multiline = true,
            ReadOnly = true,
            ScrollBars = ScrollBars.Vertical,
            BackColor = Color.White,
            Font = new Font("Consolas", 8.7f),
        };
        logPanel.Controls.Add(txtLog);
        logPanel.Controls.Add(logHead);

        Controls.Add(right);
        Controls.Add(left);
        Controls.Add(logPanel);
    }

    static Button Btn(string text, EventHandler onClick)
    {
        var b = new Button { Text = text, AutoSize = true, Margin = new Padding(2, 2, 6, 2) };
        b.Click += onClick;
        return b;
    }

    void FillLogs()
    {
        foreach (var line in m.Logs) txtLog.AppendText(line + Environment.NewLine);
        lblGost.Text = "gost: " + m.GostPath + "  ·  данные: " + m.DataDir;
    }

    void AppendLog(string s)
    {
        txtLog.AppendText(s + Environment.NewLine);
    }

    // —— прокси ——

    void RefreshProxies()
    {
        var selected = lvProxies.SelectedItems.Count > 0 ? (Guid)lvProxies.SelectedItems[0].Tag : Guid.Empty;
        lvProxies.BeginUpdate();
        lvProxies.Items.Clear();
        foreach (var p in m.Proxies)
        {
            var status = p.Alive == true ? p.LastTest : (p.Alive == false ? "не отвечает" : (p.LastTest == "" ? "не проверен" : p.LastTest));
            var item = new ListViewItem(p.Name.Length == 0 ? p.Display : p.Name)
            {
                Tag = p.Id,
                UseItemStyleForSubItems = false,
            };
            var auth = string.IsNullOrEmpty(p.User) ? "" : " · авторизация";
            var cc = string.IsNullOrEmpty(p.Country) ? "" : " · " + Flag(p.Country) + " " + p.Country;
            item.SubItems.Add($"{p.Scheme.ToUpper()} · {p.Display}{auth}{cc}").ForeColor =
                p.Alive == false ? Color.Firebrick : SystemColors.WindowText;
            item.SubItems.Add(status).ForeColor =
                p.Alive == true ? Color.Green : (p.Alive == false ? Color.Firebrick : Color.DimGray);
            lvProxies.Items.Add(item);
            if (p.Id == selected) item.Selected = true;
        }
        lvProxies.EndUpdate();
        UpdateProxyButtons();
    }

    static string Flag(string cc)
    {
        if (cc.Length != 2) return "";
        var s = "";
        foreach (var ch in cc.ToUpperInvariant())
            s += char.ConvertFromUtf32(0x1F1E6 + (ch - 'A'));
        return s;
    }

    void UpdateProxyButtons()
    {
        var has = lvProxies.SelectedItems.Count > 0;
        btnProxyTest.Enabled = has;
        btnProxyEdit.Enabled = has;
        btnProxyDelete.Enabled = has;
    }

    ProxyConfig? SelectedProxy()
    {
        var m2 = m;
        if (lvProxies.SelectedItems.Count == 0) return null;
        var id = (Guid)lvProxies.SelectedItems[0].Tag;
        return m2.Proxies.FirstOrDefault(x => x.Id == id);
    }

    void WithSelectedProxy(Action<ProxyConfig> a)
    {
        var p = SelectedProxy();
        if (p != null) a(p);
    }

    void EditSelectedProxy() => WithSelectedProxy(p => EditProxy(p));

    void EditProxy(ProxyConfig? editing)
    {
        using var d = new ProxyDialog(editing);
        if (d.ShowDialog(this) == DialogResult.OK && d.Result != null)
        {
            m.UpsertProxy(d.Result);
            RefreshProxies();
        }
    }

    void DeleteSelectedProxy()
    {
        var p = SelectedProxy();
        if (p == null) return;
        if (MessageBox.Show(this, $"Удалить прокси «{p.Name}» ({p.Display})?", "Подтверди",
                MessageBoxButtons.OKCancel, MessageBoxIcon.Question) != DialogResult.OK) return;
        m.DeleteProxy(p);
        RefreshProxies();
    }

    // —— программы ——

    void RefreshPrograms()
    {
        var selected = lvPrograms.SelectedItems.Count > 0 ? (Guid)lvPrograms.SelectedItems[0].Tag : Guid.Empty;
        _suppressCheck = true;
        lvPrograms.BeginUpdate();
        lvPrograms.Items.Clear();
        foreach (var g in m.Programs)
        {
            var proxy = m.Proxies.FirstOrDefault(x => x.Id == g.ProxyId);
            var item = new ListViewItem(g.Name) { Tag = g.Id, UseItemStyleForSubItems = false, Checked = g.Running };
            var hint = g.AutoFailover ? " · ⟳" : "";
            item.SubItems.Add($"127.0.0.1:{g.LocalPort}{hint}").ForeColor = SystemColors.WindowText;
            item.SubItems.Add(proxy?.Name ?? "— не выбран —").ForeColor = SystemColors.WindowText;
            item.SubItems.Add(g.Running ? "запущен" : "выключен").ForeColor =
                g.Running ? Color.Green : Color.DimGray;
            lvPrograms.Items.Add(item);
            if (g.Id == selected) item.Selected = true;
        }
        lvPrograms.EndUpdate();
        _suppressCheck = false;

        var running = m.Programs.Count(p => p.Running);
        lblProgStatus.Text = running > 0 ? $"● мостов запущено: {running}" : "○ мосты выключены";
        lblProgStatus.ForeColor = running > 0 ? Color.Green : Color.DimGray;

        UpdateProgramButtons();
    }

    void UpdateProgramButtons()
    {
        var p = SelectedProgram();
        var has = p != null;
        btnProgLaunch.Enabled = has && !string.IsNullOrEmpty(p!.AppPath);
        btnProgCopy.Enabled = has;
        btnProgEdit.Enabled = has;
        btnProgDelete.Enabled = has;
    }

    ProgramConfig? SelectedProgram()
    {
        if (lvPrograms.SelectedItems.Count == 0) return null;
        var id = (Guid)lvPrograms.SelectedItems[0].Tag;
        return m.Programs.FirstOrDefault(x => x.Id == id);
    }

    void WithSelectedProgram(Action<ProgramConfig> a)
    {
        var p = SelectedProgram();
        if (p != null) a(p);
    }

    void EditSelectedProgram() => WithSelectedProgram(p => EditProgram(p));

    void EditProgram(ProgramConfig? editing)
    {
        using var d = new ProgramDialog(editing);
        if (d.ShowDialog(this) == DialogResult.OK && d.Result != null)
        {
            var wasRunning = editing != null && m.IsRunning(editing.Id);
            m.UpsertProgram(d.Result);
            if (wasRunning) m.RestartBridge(d.Result.Id);
            RefreshPrograms();
        }
    }

    void DeleteSelectedProgram()
    {
        var p = SelectedProgram();
        if (p == null) return;
        if (MessageBox.Show(this, $"Удалить программу «{p.Name}»?", "Подтверди",
                MessageBoxButtons.OKCancel, MessageBoxIcon.Question) != DialogResult.OK) return;
        m.DeleteProgram(p);
        RefreshPrograms();
    }

    /// Закрытие окна сворачивает его в трей — приложение продолжает работать
    protected override void OnFormClosing(FormClosingEventArgs e)
    {
        if (!Program.ReallyExit)
        {
            e.Cancel = true;
            Hide();
            return;
        }
        base.OnFormClosing(e);
    }
}

// —— диалог прокси ——

public class ProxyDialog : Form
{
    public ProxyConfig? Result;

    readonly TextBox tbName = new(), tbHost = new(), tbPort = new(), tbUser = new(), tbPass = new();
    readonly ComboBox cbScheme = new();

    public ProxyDialog(ProxyConfig? editing)
    {
        Text = editing == null ? "Новый прокси" : "Изменить прокси";
        FormBorderStyle = FormBorderStyle.FixedDialog;
        StartPosition = FormStartPosition.CenterParent;
        MaximizeBox = MinimizeBox = false;
        ClientSize = new Size(400, 280);
        Font = new Font("Segoe UI", 9.5f);

        var table = new TableLayoutPanel { Dock = DockStyle.Fill, ColumnCount = 2, Padding = new Padding(14, 10, 14, 4) };
        table.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 32));
        table.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 68));

        void Row(string label, Control c)
        {
            table.Controls.Add(new Label { Text = label, Anchor = AnchorStyles.Left, AutoSize = true }, 0, table.RowCount);
            c.Dock = DockStyle.Fill;
            table.Controls.Add(c, 1, table.RowCount);
            table.RowCount++;
        }

        cbScheme.DropDownStyle = ComboBoxStyle.DropDownList;
        cbScheme.Items.AddRange(new object[] { "SOCKS5", "HTTP" });
        Row("Тип", cbScheme);
        Row("Название", tbName);
        Row("Хост", tbHost);
        Row("Порт", tbPort);
        Row("Логин (если есть)", tbUser);
        tbPass.UseSystemPasswordChar = true;
        Row("Пароль (если есть)", tbPass);

        var buttons = new FlowLayoutPanel { Dock = DockStyle.Bottom, Height = 44, FlowDirection = FlowDirection.RightToLeft, Padding = new Padding(14, 6, 14, 4) };
        var ok = new Button { Text = "Сохранить", DialogResult = DialogResult.OK, Width = 110 };
        var cancel = new Button { Text = "Отмена", DialogResult = DialogResult.Cancel, Width = 90 };
        buttons.Controls.Add(ok);
        buttons.Controls.Add(cancel);
        AcceptButton = ok;
        CancelButton = cancel;

        Controls.Add(table);
        Controls.Add(buttons);

        if (editing != null)
        {
            cbScheme.SelectedItem = editing.Scheme == "http" ? "HTTP" : "SOCKS5";
            tbName.Text = editing.Name;
            tbHost.Text = editing.Host;
            tbPort.Text = editing.Port.ToString();
            tbUser.Text = editing.User;
            tbPass.Text = editing.Pass;
        }
        else
        {
            cbScheme.SelectedIndex = 0;
            tbPort.Text = "1080";
        }

        ok.Click += (s, e) =>
        {
            if (string.IsNullOrWhiteSpace(tbHost.Text) || !int.TryParse(tbPort.Text, out var port) || port <= 0)
            {
                MessageBox.Show(this, "Заполни хост и порт.", "AIVA Proxy Bridge", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                return;
            }
            var p = editing ?? new ProxyConfig();
            p.Name = string.IsNullOrWhiteSpace(tbName.Text) ? tbHost.Text.Trim() : tbName.Text.Trim();
            p.Scheme = cbScheme.SelectedItem.ToString() == "HTTP" ? "http" : "socks5";
            p.Host = tbHost.Text.Trim();
            p.Port = port;
            p.User = tbUser.Text.Trim();
            p.Pass = tbPass.Text;
            p.LastTest = "";
            p.Alive = null;
            Result = p;
            DialogResult = DialogResult.OK;
        };
    }
}

// —— диалог программы ——

public class ProgramDialog : Form
{
    public ProgramConfig? Result;

    readonly TextBox tbName = new(), tbPort = new(), tbApp = new(), tbArgs = new();
    readonly ComboBox cbProxy = new();
    readonly CheckBox chkFailover = new();
    readonly CheckBox chkSepProfile = new();
    readonly CheckBox chkNoProxy = new();
    readonly BridgeManager m = BridgeManager.Shared;

    public ProgramDialog(ProgramConfig? editing)
    {
        Text = editing == null ? "Новая программа" : "Изменить программу";
        FormBorderStyle = FormBorderStyle.FixedDialog;
        StartPosition = FormStartPosition.CenterParent;
        MaximizeBox = MinimizeBox = false;
        ClientSize = new Size(470, 490);
        Font = new Font("Segoe UI", 9.5f);

        var table = new TableLayoutPanel { Dock = DockStyle.Fill, ColumnCount = 2, Padding = new Padding(14, 10, 14, 4) };
        table.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 32));
        table.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 68));

        // чипы известных приложений — тап подставляет имя, путь и аргументы
        var known = KnownApps.Detected();
        if (known.Count > 0)
        {
            var chips = new FlowLayoutPanel { FlowDirection = FlowDirection.LeftToRight, AutoSize = true, WrapContents = true };
            foreach (var app in known)
            {
                var captured = app;
                var chip = new Button { Text = app.Name, AutoSize = true, Margin = new Padding(1) };
                chip.Click += (s, e) =>
                {
                    tbName.Text = captured.Name;
                    tbApp.Text = captured.Path;
                    tbArgs.Text = captured.Args;
                };
                chips.Controls.Add(chip);
            }
            table.Controls.Add(new Label { Text = "Известные:", Anchor = AnchorStyles.Left, AutoSize = true, ForeColor = Color.DimGray }, 0, table.RowCount);
            table.Controls.Add(chips, 1, table.RowCount);
            table.RowCount++;
        }

        void Row(string label, Control c)
        {
            table.Controls.Add(new Label { Text = label, Anchor = AnchorStyles.Left, AutoSize = true }, 0, table.RowCount);
            c.Dock = DockStyle.Fill;
            table.Controls.Add(c, 1, table.RowCount);
            table.RowCount++;
        }

        Row("Название", tbName);
        Row("Порт моста", tbPort);
        cbProxy.DropDownStyle = ComboBoxStyle.DropDownList;
        cbProxy.Items.Add("— не выбран —");
        foreach (var p in m.Proxies) cbProxy.Items.Add(p.Name);
        cbProxy.SelectedIndex = 0;
        Row("Прокси", cbProxy);

        var appPanel = new Panel { Height = 26 };
        tbApp.Dock = DockStyle.Left;
        tbApp.Width = 280;
        var browse = new Button { Text = "Выбрать…", Width = 90, Left = 286 };
        browse.Click += (s, e) =>
        {
            using var ofd = new OpenFileDialog { Filter = "Приложения (*.exe)|*.exe|Все файлы (*.*)|*.*" };
            if (ofd.ShowDialog(this) == DialogResult.OK) tbApp.Text = ofd.FileName;
        };
        appPanel.Controls.Add(tbApp);
        appPanel.Controls.Add(browse);
        Row("Приложение (.exe)", appPanel);

        Row("Аргументы ({port})", tbArgs);

        // режим трафика: весь через прокси или только сайты из списка (PAC)
        var cbRoute = new ComboBox { DropDownStyle = ComboBoxStyle.DropDownList, Dock = DockStyle.Fill };
        cbRoute.Items.AddRange(new object[] { "Весь через прокси", "Только сайты из списка" });
        cbRoute.SelectedIndex = 0;
        Row("Трафик", cbRoute);

        var tbDomains = new TextBox
        {
            Multiline = true,
            ScrollBars = ScrollBars.Vertical,
            Font = new Font("Consolas", 9f),
            Height = 78,
            Dock = DockStyle.Fill,
        };
        var lblDomains = new Label { Text = "Сайты (по одному\nв строке):\ngoogle.com\n*.googleapis.com", Anchor = AnchorStyles.Left, AutoSize = true, ForeColor = Color.DimGray, Font = new Font("Segoe UI", 8.5f) };
        table.Controls.Add(lblDomains, 0, table.RowCount);
        table.Controls.Add(tbDomains, 1, table.RowCount);
        table.RowCount++;

        chkFailover.Text = "⟳ Автопереключение на другой прокси, если этот упал";
        chkFailover.AutoSize = true;
        table.Controls.Add(chkFailover, 1, table.RowCount);
        table.RowCount++;

        chkSepProfile.Text = "Отдельный профиль (для Chrome/Electron — иначе уже запущенная копия перехватит запуск)";
        chkSepProfile.AutoSize = true;
        table.Controls.Add(chkSepProfile, 1, table.RowCount);
        table.RowCount++;

        chkNoProxy.Text = "Без прокси-переменных (приложение само работает из РФ — например opencode)";
        chkNoProxy.AutoSize = true;
        table.Controls.Add(chkNoProxy, 1, table.RowCount);
        table.RowCount++;

        var hint = new Label
        {
            Text = "«▶ Приложение» запустит программу с HTTP_PROXY/HTTPS_PROXY/ALL_PROXY на мост и с аргументами выше (--proxy-server работает для Chromium-приложений: Chrome, Edge, Antigravity). Режим «Только сайты» подменяет --proxy-server на PAC-файл — работает в Chromium-приложениях, остальной трафик пойдёт напрямую.",
            AutoSize = true,
            MaximumSize = new Size(300, 0),
            ForeColor = Color.DimGray,
            Font = new Font("Segoe UI", 8.5f),
        };
        table.Controls.Add(hint, 1, table.RowCount);
        table.RowCount++;

        var buttons = new FlowLayoutPanel { Dock = DockStyle.Bottom, Height = 44, FlowDirection = FlowDirection.RightToLeft, Padding = new Padding(14, 6, 14, 4) };
        var ok = new Button { Text = "Сохранить", DialogResult = DialogResult.OK, Width = 110 };
        var cancel = new Button { Text = "Отмена", DialogResult = DialogResult.Cancel, Width = 90 };
        buttons.Controls.Add(ok);
        buttons.Controls.Add(cancel);
        AcceptButton = ok;
        CancelButton = cancel;

        Controls.Add(table);
        Controls.Add(buttons);

        cbProxy.SelectedIndexChanged += (s, e) => { };
        chkFailover.Checked = true;
        chkSepProfile.Checked = true;
        chkNoProxy.Checked = false;
        tbPort.Text = "8850";
        tbArgs.Text = "--proxy-server=http://127.0.0.1:{port}";
        if (editing != null)
        {
            tbName.Text = editing.Name;
            tbPort.Text = editing.LocalPort.ToString();
            tbApp.Text = editing.AppPath;
            tbArgs.Text = editing.LaunchArgs;
            chkFailover.Checked = editing.AutoFailover;
            chkSepProfile.Checked = editing.SeparateProfile;
            chkNoProxy.Checked = editing.NoProxyEnv;
            cbRoute.SelectedIndex = editing.RouteMode == "domains" ? 1 : 0;
            tbDomains.Text = string.Join(Environment.NewLine, editing.Domains);
            if (editing.ProxyId != null)
            {
                var idx = m.Proxies.FindIndex(p => p.Id == editing.ProxyId);
                cbProxy.SelectedIndex = idx + 1;
            }
        }

        ok.Click += (s, e) =>
        {
            if (string.IsNullOrWhiteSpace(tbName.Text) || !int.TryParse(tbPort.Text, out var port) || port <= 0)
            {
                MessageBox.Show(this, "Заполни название и порт.", "AIVA Proxy Bridge", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                return;
            }
            var g = editing ?? new ProgramConfig();
            g.Name = tbName.Text.Trim();
            g.LocalPort = port;
            g.ProxyId = cbProxy.SelectedIndex > 0 ? m.Proxies[cbProxy.SelectedIndex - 1].Id : null;
            g.AppPath = tbApp.Text.Trim();
            g.LaunchArgs = tbArgs.Text;
            g.AutoFailover = chkFailover.Checked;
            g.SeparateProfile = chkSepProfile.Checked;
            g.NoProxyEnv = chkNoProxy.Checked;
            g.RouteMode = cbRoute.SelectedIndex == 1 ? "domains" : "all";
            g.Domains = tbDomains.Lines
                .Select(l => l.Trim())
                .Where(l => l.Length > 0)
                .ToList();
            Result = g;
            DialogResult = DialogResult.OK;
        };
    }
}

// —— диалог настроек (ретраи, интервалы) ——

public class SettingsForm : Form
{
    public SettingsForm()
    {
        Text = "Настройки — AIVA Proxy Bridge";
        FormBorderStyle = FormBorderStyle.FixedDialog;
        StartPosition = FormStartPosition.CenterParent;
        MaximizeBox = MinimizeBox = false;
        ClientSize = new Size(470, 240);
        Font = new Font("Segoe UI", 9.5f);

        var s = BridgeManager.Shared.Settings;

        var lbl1 = new Label { Text = "Проверять прокси каждые", AutoSize = true, Location = new Point(16, 20) };
        var cbInterval = new ComboBox { DropDownStyle = ComboBoxStyle.DropDownList, Location = new Point(210, 16), Width = 240 };
        int[] intervals = { 30, 60, 120, 300 };
        cbInterval.Items.AddRange(new object[] { "30 секунд", "1 минуту", "2 минуты", "5 минут" });
        var idx = Array.IndexOf(intervals, s.HealthIntervalSec);
        cbInterval.SelectedIndex = idx >= 0 ? idx : 1;

        var lbl2 = new Label { Text = "Переключать прокси после неудач", AutoSize = true, Location = new Point(16, 58) };
        var cbThreshold = new ComboBox { DropDownStyle = ComboBoxStyle.DropDownList, Location = new Point(210, 54), Width = 240 };
        cbThreshold.Items.AddRange(new object[] { "1", "2", "3", "4" });
        cbThreshold.SelectedIndex = Math.Clamp(s.FailThreshold, 1, 4) - 1;

        var chk = new CheckBox
        {
            Text = "⟳ Ретраи: перезапускать мост, если gost упал или замен нет",
            AutoSize = true,
            Location = new Point(16, 96),
            Width = 440,
        };
        chk.Checked = s.AutoRestartGost;

        var lbl3 = new Label { Text = "Максимум ретраев моста", AutoSize = true, Location = new Point(16, 130) };
        var cbRetries = new ComboBox { DropDownStyle = ComboBoxStyle.DropDownList, Location = new Point(210, 126), Width = 240 };
        cbRetries.Items.AddRange(new object[] { "1", "2", "3", "4", "5" });
        cbRetries.SelectedIndex = Math.Clamp(s.GostMaxRetries, 1, 5) - 1;

        var hint = new Label
        {
            Text = "Ретрай — мост автоматически поднимается заново на том же порту: gost упал, соединение оборвалось или замен среди прокси нет. Счётчик ретраев сбрасывается, когда мост проработал стабильно 1,5 минуты.",
            Location = new Point(16, 162),
            Size = new Size(438, 44),
            ForeColor = Color.DimGray,
            Font = new Font("Segoe UI", 8.5f),
        };

        var buttons = new FlowLayoutPanel { FlowDirection = FlowDirection.RightToLeft, Location = new Point(0, 208), Size = new Size(470, 36), Padding = new Padding(14, 4, 14, 0) };
        var ok = new Button { Text = "Сохранить", DialogResult = DialogResult.OK, Width = 110 };
        var cancel = new Button { Text = "Отмена", DialogResult = DialogResult.Cancel, Width = 90 };
        buttons.Controls.Add(ok);
        buttons.Controls.Add(cancel);
        AcceptButton = ok;
        CancelButton = cancel;

        Controls.AddRange(new Control[] { lbl1, cbInterval, lbl2, cbThreshold, chk, lbl3, cbRetries, hint, buttons });

        ok.Click += (s, e) =>
        {
            BridgeManager.Shared.UpdateSettings(new AppSettings
            {
                HealthIntervalSec = intervals[cbInterval.SelectedIndex],
                FailThreshold = cbThreshold.SelectedIndex + 1,
                AutoRestartGost = chk.Checked,
                GostMaxRetries = cbRetries.SelectedIndex + 1,
            });
        };
    }
}
