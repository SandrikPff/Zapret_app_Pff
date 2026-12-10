namespace ZapretAppPff;

public partial class MainWindow
{
    private DateTimeOffset _lastEngineRestart = DateTimeOffset.MinValue;

    private void HandleWinwsExit()
    {
        if (_exiting || _activity is not null)
            return;

        var profile = _engine.Active;
        var release = _engine.ActiveRelease;
        if (_engine.ReapExited() is not { } error)
            return;

        _windows.Log($"Завершение Winws · {profile?.Name} · Flowseal {release?.Tag}. {error}");
        SetStatus(error);
        if (_stopRequested || _autoPaused || profile is null || release is null)
            return;

        var now = DateTimeOffset.UtcNow;
        if (!_prefs.AutoRecover || !ConnectionPolicy.CanRestartAfterExit(now, _lastEngineRestart))
        {
            _autoPaused = true;
            SetStatus($"{error} Стратегию можно запустить вручную.");
            return;
        }

        _lastEngineRestart = now;
        _ = RunAsync(token => RestartWinwsAsync(release, profile, token));
    }

    private async Task RestartWinwsAsync(Release release, Profile profile, CancellationToken token)
    {
        _sweepHadConnection = true;
        try
        {
            SetStatus($"Winws завершился. Перезапуск стратегии {profile.Name}…");
            _windows.EnsureAvailable(_engine.Id);
            await StartAsync(release, profile, _prefs.Filters, token);
            SetStatus($"Стратегия {profile.Name} перезапущена.");
        }
        catch
        {
            _autoPaused = true;
            throw;
        }
        finally
        {
            _sweepHadConnection = false;
        }
    }
}
