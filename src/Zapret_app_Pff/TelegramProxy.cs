using System.Diagnostics;
using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;

namespace ZapretAppPff;

internal sealed class TelegramProxy(string root, FlowsealSource source) : IDisposable
{
    private readonly WinwsEngine.Job _job = new();
    private Process? _process;
    private string ProgramPath => Path.Combine(root, "TgWsProxy_windows.exe");
    private string VersionPath => Path.Combine(root, "version.json");
    private string ConfigPath => Path.Combine(root, "TgWsProxy_data", "config.json");

    public string? Installed => File.Exists(ProgramPath) ? LocalFiles.ReadJson<ProxyVersion>(VersionPath)?.Tag : null;
    public bool Running => _process is { HasExited: false };
    public record ProxyVersion(string Tag);
    public record Settings(int Port, string Secret, bool Fallback, bool Media, bool Verbose, string DataCenters);

    public Settings ReadSettings()
    {
        var config = ReadConfig();
        return new(config["port"]?.GetValue<int>() ?? 1443,
            config["secret"]?.GetValue<string>() ?? "",
            config["cfproxy"]?.GetValue<bool>() ?? true, config["h2"]?.GetValue<bool>() ?? true,
            config["verbose"]?.GetValue<bool>() ?? false,
            config["dc_ip"] is JsonArray endpoints ? string.Join(Environment.NewLine, endpoints.Select(node => node?.GetValue<string>())) :
                "2:149.154.167.220\r\n4:149.154.167.220");
    }

    private JsonObject ReadConfig() => File.Exists(ConfigPath)
        ? JsonNode.Parse(File.ReadAllText(ConfigPath))?.AsObject() ?? new() : new();

    public async Task SaveSettingsAsync(Settings settings, CancellationToken token)
    {
        if (settings.Port is < 1 or > 65535)
            throw new InvalidDataException("Порт TG WS должен быть от 1 до 65535.");
        var secret = settings.Secret.Trim().ToLowerInvariant();
        if (secret.Length == 0)
            secret = Convert.ToHexString(RandomNumberGenerator.GetBytes(16)).ToLowerInvariant();
        if (!Regex.IsMatch(secret, @"\A[0-9a-f]{32}\z"))
            throw new InvalidDataException("Secret должен содержать 32 шестнадцатеричных символа.");

        var endpoints = settings.DataCenters.Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
        foreach (var endpoint in endpoints)
        {
            var parts = endpoint.Split(':', 2);
            if (parts.Length != 2 || !int.TryParse(parts[0], out var dc) || dc is < 1 or > 5 ||
                !IPAddress.TryParse(parts[1], out _))
                throw new InvalidDataException("Введите адреса DC по одному на строку в формате «номер:IP».");
        }

        var config = ReadConfig();
        var previous = config.ToJsonString();
        config["host"] = IPAddress.Loopback.ToString();
        config["port"] = settings.Port;
        config["secret"] = secret;
        config["cfproxy"] = settings.Fallback;
        config["h2"] = settings.Media;
        config["verbose"] = settings.Verbose;
        config["dc_ip"] = new JsonArray(endpoints.Select(endpoint => (JsonNode?)JsonValue.Create(endpoint)).ToArray());
        config["check_updates"] = false;
        config["autostart"] = false;

        var restart = Running;
        if (restart)
            await StopAsync();
        try
        {
            LocalFiles.WriteText(ConfigPath, config.ToJsonString());
            if (restart)
                await StartAsync(token);
        }
        catch
        {
            LocalFiles.WriteText(ConfigPath, previous);
            if (restart)
                await StartAsync(CancellationToken.None);
            throw;
        }
    }

    public async Task InstallAsync(ReleaseAsset asset, CancellationToken token)
    {
        Directory.CreateDirectory(root);
        var stage = Path.Combine(root, Guid.NewGuid().ToString("N") + ".download");
        var backup = stage + ".backup";
        var restart = Running;
        var previousTag = Installed;
        var changed = false;
        try
        {
            await source.DownloadAsync(asset, stage, token);
            ProfileCatalog.ValidateWindowsExecutable(stage);
            token.ThrowIfCancellationRequested();
            await StopAsync();
            if (File.Exists(ProgramPath))
                File.Replace(stage, ProgramPath, backup);
            else
                File.Move(stage, ProgramPath);
            changed = true;
            LocalFiles.WriteJson(VersionPath, new ProxyVersion(asset.Tag));
            if (restart)
                await StartAsync(token);
        }
        catch
        {
            if (changed)
            {
                if (File.Exists(backup))
                    File.Move(backup, ProgramPath, overwrite: true);
                else
                    File.Delete(ProgramPath);
                if (previousTag is null)
                    File.Delete(VersionPath);
                else
                    LocalFiles.WriteJson(VersionPath, new ProxyVersion(previousTag));
            }
            if (restart && !Running)
                await StartAsync(CancellationToken.None);
            throw;
        }
        finally
        {
            TryDelete(stage);
            TryDelete(backup);
        }
    }

    public async Task StartAsync(CancellationToken token)
    {
        if (Running)
            return;
        _process?.Dispose();
        _process = null;
        token.ThrowIfCancellationRequested();
        var settings = ReadSettings();
        await SaveSettingsAsync(settings, token);
        settings = ReadSettings();
        // Catch a port already occupied by an unrelated process before launching.
        var listener = new TcpListener(IPAddress.Loopback, settings.Port) { ExclusiveAddressUse = true };
        try { listener.Start(); }
        finally { listener.Stop(); }

        var process = Process.Start(WindowsTools.Hidden(ProgramPath, "--portable")) ??
            throw new InvalidOperationException("Не удалось запустить TG WS.");
        _process = process;
        try
        {
            _job.Add(process);
            using var deadline = CancellationTokenSource.CreateLinkedTokenSource(token);
            deadline.CancelAfter(TimeSpan.FromSeconds(15));
            while (!process.HasExited)
            {
                deadline.Token.ThrowIfCancellationRequested();
                try
                {
                    using var client = new TcpClient(AddressFamily.InterNetwork);
                    await client.ConnectAsync(IPAddress.Loopback, settings.Port, deadline.Token);
                    if (!process.HasExited)
                        return;
                }
                catch (SocketException) { }
                await Task.Delay(250, deadline.Token);
            }
            throw new InvalidOperationException("TG WS завершился до открытия локального порта.");
        }
        catch
        {
            await StopAsync();
            throw;
        }
    }

    public async Task StopAsync()
    {
        var process = _process;
        _process = null;
        if (process is null)
            return;
        using (process)
        {
            if (!process.HasExited)
            {
                try { process.Kill(entireProcessTree: true); }
                catch (InvalidOperationException) when (process.HasExited) { }
                await process.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(5));
            }
        }
    }

    public void OpenTelegram()
    {
        if (!Running)
            throw new InvalidOperationException("Сначала запустите TG WS.");
        var settings = ReadSettings();
        if (!Regex.IsMatch(settings.Secret, @"\A[0-9a-f]{32}\z", RegexOptions.IgnoreCase) ||
            settings.Port is < 1 or > 65535)
            throw new InvalidDataException("Проверьте параметры TG WS.");
        using var process = Process.Start(new ProcessStartInfo(
            $"tg://proxy?server=127.0.0.1&port={settings.Port}&secret=dd{settings.Secret}") { UseShellExecute = true });
    }

    private static void TryDelete(string path)
    {
        try { File.Delete(path); }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }

    public void Dispose()
    {
        _job.Dispose();
        _process?.Dispose();
    }
}
