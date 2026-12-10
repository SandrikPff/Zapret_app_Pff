using System.Diagnostics;
using System.Globalization;
using System.Windows;

namespace ZapretAppPff;

public partial class MainWindow
{
    private static readonly string AppVersion = typeof(MainWindow).Assembly.GetName().Version!.ToString(3);
    private static readonly TimeSpan AppUpdateRetry = TimeSpan.FromMinutes(5);
    private static readonly TimeSpan AppUpdateInterval = TimeSpan.FromHours(1);
    private DateTimeOffset _lastAppCheck;
    private DateTimeOffset _nextAppCheck;
    private string UpdateDirectory => Path.Combine(_windows.Data, "app-updates");
    private string? _failedAppUpdateTag;
    private string ReceiptPath => Path.Combine(UpdateDirectory, "pending.json");
    private sealed record UpdateReceipt(string Tag, string File);

    private Task PrepareUpdateTestAsync(CancellationToken token)
    {
#if UPDATE_TEST
        return BootstrapAsync();
        async Task BootstrapAsync()
        {
            if (_prefs.UpdateTestInitialized)
                return;
            if (_release?.Tag != "1.10.4")
            {
                var old = await _source.FlowsealVersionAsync("1.10.4", token);
                var staged = await _store.PrepareUpdateAsync(old,
                    status => Dispatcher.InvokeAsync(() => SetStatus(status)), token);
                _windows.PrepareLists(staged, _prefs.Filters);
                _store.SetCurrent(staged, _release);
                _release = staged;
                ResetRanking();
                SyncFakeFields();
            }
            Save(_prefs with { UpdateTestInitialized = true });
        }
#else
        return Task.CompletedTask;
#endif
    }

    private async Task InitializeAppUpdateAsync(CancellationToken token)
    {
        if (LocalFiles.ReadJson<UpdateReceipt>(ReceiptPath) is { } receipt &&
            Guid.TryParseExact(Path.GetFileNameWithoutExtension(receipt.File), "N", out _) &&
            receipt.File.EndsWith(".exe", StringComparison.Ordinal))
        {
            if (Version.TryParse(receipt.Tag.TrimStart('v', 'V'), out var version) &&
                version <= Version.Parse(AppVersion))
            {
                ShowUpdateNotice("app", "installed-" + receipt.Tag, "Zapret_app_Pff обновился",
                    $"Установлена версия {AppVersion}.", null);
            }
            else
            {
                _failedAppUpdateTag = receipt.Tag;
                ShowUpdateNotice("app", "failed-" + receipt.Tag, "Самообновление не завершилось",
                    $"Доступна версия {receipt.Tag}. Сейчас установлена {AppVersion}.",
                    () => AfterActivityAsync(ct => CheckAppAsync(true, ct)));
            }
            TryDeleteUpdateFile(ReceiptPath);
        }
        if (Directory.Exists(UpdateDirectory))
        {
            foreach (var file in Directory.EnumerateFiles(UpdateDirectory, "*.exe"))
                if (Guid.TryParseExact(Path.GetFileNameWithoutExtension(file), "N", out _))
                    TryDeleteUpdateFile(file);
        }
        try { await CheckAppAsync(false, token, startup: true); }
        catch (Exception ex) when (!token.IsCancellationRequested) { _windows.Log($"Zapret_app_Pff: {ex}"); }
    }

    private async Task InitializeProxyAsync(CancellationToken token)
    {
        if (_proxy.Installed is not null || _prefs.StartProxyWithApp || _resumeProxy)
        {
            try
            {
                if (_proxy.Installed is not null)
                    await CheckProxyAsync(false, token);
                if (_prefs.StartProxyWithApp || _resumeProxy)
                {
                    if (_proxy.Installed is null)
                        await CheckProxyAsync(true, token);
                    await _proxy.StartAsync(token);
                }
            }
            catch (Exception ex) when (!token.IsCancellationRequested)
            {
                _windows.Log($"TG WS: {ex}");
                SetStatus($"TG WS: {UserError(ex)}");
                if (_proxy.Installed is not null && (_prefs.StartProxyWithApp || _resumeProxy) && !_proxy.Running)
                {
                    try { await _proxy.StartAsync(token); }
                    catch (Exception startError) when (!token.IsCancellationRequested) { _windows.Log(startError.ToString()); }
                }
            }
            SyncProxyFields();
        }
    }

    private void TryDeleteUpdateFile(string path)
    {
        try { File.Delete(path); }
        catch (IOException ex) { _windows.Log(ex.Message); }
        catch (UnauthorizedAccessException ex) { _windows.Log(ex.Message); }
    }

    private Task AutomaticAppCheckAsync(bool fromTray = false)
    {
        var now = DateTimeOffset.UtcNow;
        if (_exiting || _activity is not null || !_prefs.AutoUpdateApp ||
            (fromTray ? now - _lastAppCheck < TimeSpan.FromMinutes(2) : now < _nextAppCheck))
            return Task.CompletedTask;

        return RunAsync(token => CheckAppAsync(false, token));
    }

    private async Task CheckAppAsync(bool manual, CancellationToken token, bool startup = false)
    {
        _lastAppCheck = DateTimeOffset.UtcNow;
        _nextAppCheck = _lastAppCheck + AppUpdateRetry;
        var asset = await _source.LatestAppAsync(token);
        if (!FlowsealSource.IsNewer(asset.Tag, AppVersion))
        {
            _nextAppCheck = DateTimeOffset.UtcNow + AppUpdateInterval;
            if (manual)
                SetStatus($"Zapret_app_Pff {AppVersion} уже актуален.");
            return;
        }

        if (!manual && asset.Tag == _failedAppUpdateTag)
        {
            _nextAppCheck = DateTimeOffset.UtcNow + AppUpdateInterval;
            return;
        }
        var inUse = _engine.IsRunning || _proxy.Running;
        if (manual || (_prefs.AutoUpdateApp && (startup || !inUse)))
        {
            try
            {
                await InstallAppAsync(asset, token);
                return;
            }
            catch (Exception ex) when (!token.IsCancellationRequested)
            {
                _windows.Log($"Обновление приложения: {ex}");
                ShowUpdateNotice("app", asset.Key, "Не удалось обновить Zapret_app_Pff",
                    $"Доступна версия {asset.Tag}. {UserError(ex)}",
                    () => AfterActivityAsync(ct => CheckAppAsync(true, ct)), replace: true);
                SetStatus("Обновление приложения не установлено.");
                return;
            }
        }
        if (!_prefs.AutoUpdateApp)
            _nextAppCheck = DateTimeOffset.UtcNow + AppUpdateInterval;
        ShowUpdateNotice("app", asset.Key, "Вышел новый Zapret_app_Pff",
            $"Доступна версия {asset.Tag}. Сейчас установлена {AppVersion}." +
            (_prefs.AutoUpdateApp && inUse ? " Автоустановка начнётся после отключения или при новом запуске." : ""),
            () => AfterActivityAsync(ct => CheckAppAsync(true, ct)));
    }

    private async Task InstallAppAsync(ReleaseAsset asset, CancellationToken token)
    {
        Directory.CreateDirectory(UpdateDirectory);
        var name = Guid.NewGuid().ToString("N") + ".exe";
        var destination = Path.Combine(UpdateDirectory, name);
        var started = false;
        try
        {
            SetStatus($"Скачивание Zapret_app_Pff {asset.Tag}…");
            await _source.DownloadAsync(asset, destination, token);
            ProfileCatalog.ValidateWindowsExecutable(destination);
            if (!Version.TryParse(asset.Tag.TrimStart('v', 'V'), out var expected))
                throw new InvalidDataException("Версия установщика не распознана.");
            var info = FileVersionInfo.GetVersionInfo(destination);
            if (new Version(info.FileMajorPart, info.FileMinorPart, info.FileBuildPart) != expected)
                throw new InvalidDataException("Версия установщика отличается от тега релиза.");
            token.ThrowIfCancellationRequested();

            CommitAccent();
            LocalFiles.WriteJson(ReceiptPath, new UpdateReceipt(asset.Tag, name));
            var setup = WindowsTools.Hidden(destination, "--wait-pid", Environment.ProcessId.ToString(CultureInfo.InvariantCulture));
            setup.WorkingDirectory = UpdateDirectory;
            if (!IsVisible)
                setup.ArgumentList.Add("--tray");
            if (_engine.IsRunning || _autoConnectPending)
                setup.ArgumentList.Add("--resume");
            if (_proxy.Running || _resumeProxy)
                setup.ArgumentList.Add("--proxy");
            using var installer = Process.Start(setup) ?? throw new InvalidOperationException("Не удалось запустить установщик.");
            started = true;
            _exiting = true;
            _stopRequested = true;
            Application.Current.Shutdown();
        }
        finally
        {
            if (!started)
                File.Delete(destination);
        }
    }

    private async Task CheckProxyAsync(bool manual, CancellationToken token)
    {
        var installed = _proxy.Installed;
        var asset = await _source.LatestProxyAsync(token);
        if (!FlowsealSource.IsNewer(asset.Tag, installed))
        {
            if (manual)
                SetStatus($"TG WS {installed} уже актуален.");
            return;
        }

        var message = installed is null ? $"Доступна версия {asset.Tag}." :
            $"Доступна версия {asset.Tag}. Сейчас установлена {installed}.";
        if (!manual && !_prefs.AutoUpdateProxy)
        {
            ShowUpdateNotice("proxy", asset.Key, "Вышел новый TG WS", message,
                () => AfterActivityAsync(ct => CheckProxyAsync(true, ct)));
            return;
        }

        try
        {
            SetStatus($"Скачивание TG WS {asset.Tag}…");
            await _proxy.InstallAsync(asset, token);
            CloseNotice("proxy");
            SyncProxyFields();
            SetStatus($"Установлен TG WS {asset.Tag}.");
            if (installed is not null)
                ShowUpdateNotice("proxy", "installed-" + asset.Key, "TG WS обновился",
                    $"Установлена версия {asset.Tag}.", null);
        }
        catch (Exception ex) when (!token.IsCancellationRequested)
        {
            ShowUpdateNotice("proxy", asset.Key, "Не удалось обновить TG WS", message + " " + UserError(ex),
                () => AfterActivityAsync(ct => CheckProxyAsync(true, ct)), replace: true);
            throw;
        }
    }

    private void SyncProxyFields()
    {
        try
        {
            var settings = _proxy.ReadSettings();
            ProxyPort.Text = settings.Port.ToString(CultureInfo.InvariantCulture);
            ProxySecret.Password = settings.Secret;
            ProxyFallback.IsChecked = settings.Fallback;
            ProxyMedia.IsChecked = settings.Media;
            ProxyVerbose.IsChecked = settings.Verbose;
            ProxyDc.Text = settings.DataCenters;
        }
        catch (Exception ex)
        {
            _windows.Log($"Настройки TG WS: {ex}");
        }
        RefreshProxyState();
    }

    private void RefreshProxyState()
    {
        ProxyStatus.Text = _proxy.Running ? $"Работает · TG WS {_proxy.Installed}" :
            _proxy.Installed is { } tag ? $"Выключен · TG WS {tag}" : "TG WS ещё не установлен.";
        ProxyPower.Content = _proxy.Running ? "Остановить" : _proxy.Installed is null ? "Установить и запустить" : "Запустить";
        ProxyOpen.IsEnabled = _proxy.Running;
    }

    private async void ProxyPowerClick(object sender, RoutedEventArgs e) => await RunAsync(async token =>
    {
        if (_proxy.Running)
            await _proxy.StopAsync();
        else
        {
            if (_proxy.Installed is null)
                await CheckProxyAsync(true, token);
            await _proxy.StartAsync(token);
            SyncProxyFields();
        }
    });

    private async void ProxyApplyClick(object sender, RoutedEventArgs e) => await RunAsync(async token =>
    {
        if (!int.TryParse(ProxyPort.Text, NumberStyles.None, CultureInfo.InvariantCulture, out var port))
            throw new InvalidDataException("Укажите порт TG WS числом.");
        await _proxy.SaveSettingsAsync(new(port, ProxySecret.Password, ProxyFallback.IsChecked == true,
            ProxyMedia.IsChecked == true, ProxyVerbose.IsChecked == true, ProxyDc.Text), token);
        SyncProxyFields();
        SetStatus("Настройки TG WS сохранены.");
    });

    private void OpenTelegram()
    {
        try { _proxy.OpenTelegram(); }
        catch (Exception ex) { SetStatus(UserError(ex)); }
    }

    private void ProxyOpenClick(object sender, RoutedEventArgs e) => OpenTelegram();
    private async void ProxyUpdateClick(object sender, RoutedEventArgs e) => await RunAsync(token => CheckProxyAsync(true, token));
    private async void AppUpdateClick(object sender, RoutedEventArgs e) => await RunAsync(token => CheckAppAsync(true, token));
}
