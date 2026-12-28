using System.Reflection;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Threading;

namespace ZapretAppPff;

// Run only on a fresh, disposable GitHub Windows runner. Exercise real XAML and the
// actual process lifecycle, using this test exe as an inert substitute for Winws.
internal static class WindowChecks
{
    [STAThread]
    public static int Main(string[] args)
    {
        if (args is ["--idle-child"])
        {
            Thread.Sleep(TimeSpan.FromMinutes(1));
            return 0;
        }

        if (Environment.GetEnvironmentVariable("GITHUB_ACTIONS") != "true" || Directory.Exists(WindowsTools.Home))
            throw new InvalidOperationException("Run the window checks on a clean Windows CI machine.");
        var app = new App();
        app.InitializeComponent();
        return app.Run();
    }
}

public partial class App : Application
{
    protected override async void OnStartup(StartupEventArgs e)
    {
        try
        {
            await TestWindow();
            Shutdown(0);
        }
        catch (Exception ex)
        {
            Console.Error.WriteLine(ex);
            Shutdown(1);
        }
    }

    private static async Task TestWindow()
    {
        var tools = new WindowsTools();
        var prefs = new Preferences { AutoConnect = false, StartInTray = false, AutoTest = false };
        LocalFiles.WriteJson(tools.SettingsPath, prefs);
        var root = Directory.CreateTempSubdirectory("pff-test").FullName;
        var best = new Profile("best", "Leader", 0, ["--idle-child"]);
        var other = new Profile("other", "Manual", 1, ["--idle-child"]);
        var package = new Release("test", root, [best, other], []) { Executable = Environment.ProcessPath! };
        Directory.CreateDirectory(package.Bin);
        var results = new Dictionary<string, ProfileResult> {
            [best.Id] = new(best.Id, [new("discord.com:443", true, 10, "HTTP 200")]),
            [other.Id] = new(other.Id, [new("discord.com:443", true, 20, "HTTP 200")])
        };
        using var window = new MainWindow(false, false, false);
        const BindingFlags flags = BindingFlags.Instance | BindingFlags.NonPublic;
        var type = typeof(MainWindow);
        type.GetField("_release", flags)!.SetValue(window, package);
        type.GetField("_results", flags)!.SetValue(window, results);
        type.GetMethod("Refresh", flags)!.Invoke(window, null);
        var engine = (WinwsEngine)type.GetField("_engine", flags)!.GetValue(window)!;
        window.Show();
        await Idle();
        var rows = (ItemsControl)window.FindName("ProfileRows");
        Button Row(int index) => Child<Button>(rows.ItemContainerGenerator.ContainerFromIndex(index));
        var power = (Button)window.FindName("PowerButton");
        var test = (Button)window.FindName("TestButton");
        var full = (Button)window.FindName("FullTestButton");
        var theme = (CheckBox)window.FindName("LightThemeToggle");
        var status = (TextBlock)window.FindName("StatusText");
        var hero = (TextBlock)window.FindName("HeroTitle");
        var dark = CheckHelp(test, window);
        theme.IsChecked = true;
        theme.RaiseEvent(new RoutedEventArgs(CheckBox.ClickEvent));
        await Idle();
        var light = CheckHelp(test, window);
        Check(dark != light, "The tooltip did not change with the palette.");
        Console.WriteLine($"Dark/light tooltip backgrounds: {dark} / {light}.");
        var manual = Row(1);
        Check(manual.IsEnabled && AutomationProperties.GetName(manual).Contains("Manual") &&
            manual.ActualWidth > rows.ActualWidth * .9, "Second row must be one full-width button.");
        foreach (var x in new[] { 15.0, 60, manual.ActualWidth * .5, manual.ActualWidth - 25 })
        {
            var point = manual.TranslatePoint(new Point(x, manual.ActualHeight / 2), window);
            var hit = window.InputHitTest(point) as DependencyObject;
            while (hit != null && hit is not Button) hit = VisualTreeHelper.GetParent(hit);
            Check(hit == manual, $"Click at {x} missed the row.");
        }
        await Click(manual);
        Check(engine.Active == other && hero.Text == other.Name && !Row(1).IsEnabled, status.Text);
        Check(!full.IsEnabled && test.IsEnabled, "An active strategy must disable the full sweep.");
        int? pid = engine.Id;
        await Click(test);
        Check(engine.Id == pid && engine.IsRunning && engine.Active == other, "A connection check replaced the process.");
        await Click(power);
        Check(!engine.IsRunning && hero.Text == other.Name, "Disconnect forgot the manually selected row.");
        await Click(power);
        Check(engine.Active == other, "Power reconnected to the leader instead of the selected strategy.");
        var oldPid = engine.Id!.Value;
        using (var child = System.Diagnostics.Process.GetProcessById(oldPid))
        {
            Check(child.MainModule?.FileName == Environment.ProcessPath, "Expected the test child.");
            child.Kill();
        }
        for (int wait = 0; wait < 200 &&
            (engine.Id == oldPid || engine.Active != other || type.GetField("_activity", flags)!.GetValue(window) != null); wait++)
            await Task.Delay(50);
        await Idle();
        Check(engine.IsRunning && engine.Active == other && engine.Id != oldPid,
            "An unexpected exit must restart the manually selected strategy.");
        Console.WriteLine("Recovered the pinned strategy after an unexpected exit.");
        await Click(Row(0));
        Check(engine.Active == best, "Direct row switch failed.");
        await Click(power);
        Check(!engine.IsRunning && full.IsEnabled, "Disconnect did not make tests available.");
        Console.WriteLine("Row hit targets, live manual switch, reconnect, and non-interrupting check passed.");
        window.Hide();

        async Task Idle()
        {
            await window.Dispatcher.InvokeAsync(window.UpdateLayout, DispatcherPriority.ApplicationIdle);
        }

        async Task Click(Button button)
        {
            Check(button.IsEnabled, "Expected an enabled button.");
            button.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            for (int wait = 0; wait < 200 && type.GetField("_activity", flags)!.GetValue(window) != null; wait++)
                await Task.Delay(50);
            await Idle();
            Check(type.GetField("_activity", flags)!.GetValue(window) == null, "Operation timed out.");
        }
    }

    private static Color CheckHelp(Button button, Window window)
    {
        var tip = new ToolTip { Content = button.ToolTip, PlacementTarget = button, IsOpen = true };
        try
        {
            tip.ApplyTemplate();
            tip.UpdateLayout();
            var text = Child<TextBlock>(tip);
            var background = ((SolidColorBrush)Child<Border>(tip).Background).Color;
            Check(text.Text == button.ToolTip.ToString() && !string.IsNullOrWhiteSpace(text.Text) &&
                background == ((SolidColorBrush)window.FindResource("SurfaceBrush")).Color &&
                ((SolidColorBrush)text.Foreground).Color == ((SolidColorBrush)window.FindResource("TextBrush")).Color &&
                ((SolidColorBrush)text.Foreground).Color != background, "Unreadable or unthemed tooltip.");
            return background;
        }
        finally { tip.IsOpen = false; }
    }

    private static T Child<T>(DependencyObject root) where T : DependencyObject
    {
        for (int i = 0; i < VisualTreeHelper.GetChildrenCount(root); i++)
        {
            var next = VisualTreeHelper.GetChild(root, i);
            if (next is T match) return match;
            if (Child<T>(next) is { } nested) return nested;
        }
        return null!;
    }

    private static void Check(bool success, string failure)
    {
        if (!success) throw new InvalidOperationException(failure);
    }
}
