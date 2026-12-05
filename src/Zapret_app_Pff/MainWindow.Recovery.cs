using System.ComponentModel;
using System.Net.NetworkInformation;

namespace ZapretAppPff;

public partial class MainWindow
{
    private async Task MonitorConnectionAsync()
    {
        if (_exiting || _activity is not null || _healthChecking || !_prefs.AutoRecover ||
            _autoPaused || !_followBest || _engine.Active is not { } current ||
            !NetworkInterface.GetIsNetworkAvailable())
            return;

        _healthChecking = true;
        try
        {
            var responds = await Benchmarks.DiscordRespondsAsync(CancellationToken.None);
            if (_exiting || _activity is not null || !ReferenceEquals(_engine.Active, current) ||
                !_prefs.AutoRecover || !_followBest)
                return;
            _discordFailures = responds ? 0 : _discordFailures + 1;
            if (_discordFailures < 2 || DateTimeOffset.UtcNow - _lastRecovery < TimeSpan.FromMinutes(2) ||
                !await Benchmarks.InternetRespondsAsync(CancellationToken.None))
                return;
            if (_exiting || _activity is not null || !ReferenceEquals(_engine.Active, current) || !_prefs.AutoRecover)
                return;
            if (_engine.ActiveRelease is { } release)
                await RunAsync(token => RecoverConnectionAsync(release, current, token));
        }
        catch (Exception ex) when (!_exiting)
        {
            _windows.Log($"Проверка соединения: {ex}");
        }
        finally
        {
            _healthChecking = false;
        }
    }

    private async Task RecoverConnectionAsync(Release release, Profile previous, CancellationToken token)
    {
        _lastRecovery = DateTimeOffset.UtcNow;
        _discordFailures = 0;
        var alternatives = Benchmarks.Sort(release.Profiles, _results)
            .Where(profile => profile.Id != previous.Id).Take(3).ToArray();
        if (alternatives.Length == 0)
            return;

        _sweepHadConnection = true;
        var selected = false;
        try
        {
            SetStatus("Discord перестал отвечать. Проверяем запасные стратегии…");
            foreach (var alternative in alternatives)
            {
                token.ThrowIfCancellationRequested();
                await _engine.StopAsync();
                try
                {
                    await StartAsync(release, alternative, _prefs.Filters, token);
                    if (await Benchmarks.DiscordRespondsAsync(token) && _engine.IsRunning)
                    {
                        selected = true;
                        SetStatus($"Связь восстановлена · {alternative.Name}.");
                        return;
                    }
                }
                catch (Exception ex) when (ex is IOException or InvalidOperationException or Win32Exception)
                {
                    _windows.Log($"Быстрый подбор {alternative.Id}: {ex}");
                }
            }
            SetStatus("Запасные стратегии не восстановили Discord. Возвращаем прежнюю.");
        }
        finally
        {
            _sweepHadConnection = false;
            if (!selected)
                await RestoreConnectionAsync(release, previous);
        }
    }
}
