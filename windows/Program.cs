using System.Diagnostics;
using System.Drawing.Drawing2D;

namespace AIVAProxyBridge;

internal static class Program
{
    public static bool ReallyExit;

    [STAThread]
    static void Main()
    {
        bool createdNew;
        using (var mutex = new Mutex(true, "Local\\AIVAProxyBridge", out createdNew))
        {
            if (!createdNew)
            {
                MessageBox.Show("AIVA Proxy Bridge уже запущен — посмотри значок-мост у часов в трее.",
                    "AIVA Proxy Bridge", MessageBoxButtons.OK, MessageBoxIcon.Information);
                return;
            }
            ApplicationConfiguration.Initialize();
            Application.Run(new TrayContext());
        }
    }
}

/// Приложение живёт в трее: значок-арка (оранжевый — мосты работают), панель по клику
public class TrayContext : ApplicationContext
{
    readonly NotifyIcon tray;
    MainForm? form;
    Icon currentIcon;

    public TrayContext()
    {
        currentIcon = MakeIcon(false);

        var menu = new ContextMenuStrip();
        menu.Items.Add("Открыть панель", null, (s, e) => ShowForm());
        menu.Items.Add("Проверить все прокси", null, (s, e) => BridgeManager.Shared.CheckAll());
        menu.Items.Add("Проверить обновления", null, (s, e) => CheckUpdates());
        menu.Items.Add("Настройки", null, (s, e) => ShowSettings());
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add("Выход", null, (s, e) => ExitApp());

        tray = new NotifyIcon
        {
            Icon = currentIcon,
            Text = "AIVA Proxy Bridge — мосты выключены",
            ContextMenuStrip = menu,
            Visible = true,
        };
        tray.DoubleClick += (s, e) => ShowForm();

        BridgeManager.Shared.BridgeStateChanged += UpdateIcon;
    }

    void UpdateIcon()
    {
        try
        {
            var running = BridgeManager.Shared.Programs.Count(p => p.Running);
            var old = currentIcon;
            currentIcon = MakeIcon(running > 0);
            tray.Icon = currentIcon;
            tray.Text = running > 0
                ? $"AIVA Proxy Bridge — мостов запущено: {running}"
                : "AIVA Proxy Bridge — мосты выключены";
            old.Dispose();
        }
        catch { }
    }

    /// Значок-мост: арка с узлами; включён — фирменный оранжевый, выключен — серый
    static Icon MakeIcon(bool active)
    {
        using var bmp = new Bitmap(16, 16);
        using (var g = Graphics.FromImage(bmp))
        {
            g.SmoothingMode = SmoothingMode.AntiAlias;
            var color = active ? Color.FromArgb(255, 59, 0) : Color.FromArgb(70, 70, 70);
            using var pen = new Pen(color, 1.6f) { StartCap = LineCap.Round, EndCap = LineCap.Round };
            g.DrawArc(pen, 4f, 1.5f, 10f, 10f, 180f, 180f);
            using var fill = new SolidBrush(color);
            g.FillEllipse(fill, 2.4f, 4.8f, 3.2f, 3.2f);
            g.FillEllipse(fill, 10.4f, 4.8f, 3.2f, 3.2f);
            using var packet = new SolidBrush(active ? Color.White : color);
            g.FillEllipse(packet, 7.4f, 0.3f, 3.2f, 3.2f);
        }
        return (Icon)Icon.FromHandle(bmp.GetHicon()).Clone();
    }

    void ShowForm()
    {
        if (form == null || form.IsDisposed)
        {
            form = new MainForm();
            form.Show();
        }
        else
        {
            form.Show();
            form.Activate();
        }
    }

    void ShowSettings()
    {
        if (form == null || form.IsDisposed) ShowForm();
        var f = form;
        if (f == null || !f.IsHandleCreated) return;
        f.BeginInvoke(() =>
        {
            using var sf = new SettingsForm();
            sf.ShowDialog(f);
        });
    }

    void CheckUpdates()
    {
        if (form == null || form.IsDisposed) ShowForm();
        var f = form;
        var current = Updater.CurrentVersion;
        Task.Run(() =>
        {
            var tag = Updater.LatestTag();
            if (f == null || !f.IsHandleCreated) return;
            f.BeginInvoke(() =>
            {
                if (tag == null)
                {
                    MessageBox.Show(f,
                        "Не удалось связаться с GitHub. Проверь вручную: " + Updater.ReleasesUrl,
                        "Обновления", MessageBoxButtons.OK, MessageBoxIcon.Information);
                }
                else if (Updater.IsNewer(tag, current))
                {
                    var answer = MessageBox.Show(f,
                        $"Доступна новая версия {tag}.\nУстановлена: {current}. Открыть страницу загрузки?",
                        "Обновления", MessageBoxButtons.YesNo, MessageBoxIcon.Question);
                    if (answer == DialogResult.Yes)
                    {
                        try { Process.Start(new ProcessStartInfo(Updater.ReleasesUrl) { UseShellExecute = true }); }
                        catch { }
                    }
                }
                else
                {
                    MessageBox.Show(f, $"У тебя последняя версия ({current}).",
                        "Обновления", MessageBoxButtons.OK, MessageBoxIcon.Information);
                }
            });
        });
    }

    void ExitApp()
    {
        Program.ReallyExit = true;
        tray.Visible = false;
        form?.Close();
        Application.Exit();
    }
}
