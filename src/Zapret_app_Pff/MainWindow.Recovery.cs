using System.Net.NetworkInformation;

namespace ZapretAppPff;

public partial class MainWindow
{
    private DateTimeOffset _lastEngineRestart = DateTimeOffset.MinValue;
    private DateTimeOffset _lastNetworkCheck = DateTimeOffset.MinValue;
    private DateTimeOffset _lastSwitch = DateTimeOffset.MinValue;
    private CancellationTokenSource? _networkCheck;
    private string? _connectedNetwork;
    private bool _networkLost;

    private void AvailabilityChanged(object? sender, NetworkAvailabilityEventArgs e) =>
        Dispatcher.InvokeAsync(() =>
        {
            if (!e.IsAvailable)
            {
                _networkCheck?.Cancel();
                _networkLost = _engine.Active is not null;
            }
            else
                ScheduleNetworkCheck();
        });

    private void AddressChanged(object? sender, EventArgs e) =>
        Dispatcher.InvokeAsync(ScheduleNetworkCheck);

    private bool CanReviewNetwork() =>
        !_exiting && !_stopRequested && _activity is null && _engine.IsRunning &&
        ConnectionPolicy.CanSwitch(_prefs.AutoRecover, _prefs.AutoConnect, ManualProfile is not null,
            DateTimeOffset.UtcNow, _lastSwitch);

    private void ScheduleNetworkCheck()
    {
        if (!CanReviewNetwork() || _engine.Active is not { } active)
            return;
        _networkCheck?.Cancel();
        _networkCheck = new CancellationTokenSource();
        _ = CheckRestoredNetworkAsync(active, _networkCheck);
    }

    private async Task CheckRestoredNetworkAsync(Profile active, CancellationTokenSource check)
    {
        var token = check.Token;
        try
        {
            // Windows can report several address changes for one reconnect (including IPv6 churn).
            await Task.Delay(TimeSpan.FromSeconds(6), token);
            if (!NetworkInterface.GetIsNetworkAvailable() || !CanReviewNetwork()) return;
            var network = Benchmarks.NetworkKey();
            if (!_networkLost && _connectedNetwork == network) return;
            _connectedNetwork = network;
            _networkLost = false;
            if (DateTimeOffset.UtcNow - _lastNetworkCheck < TimeSpan.FromMinutes(2) ||
                _release is null || ConnectionPolicy.Standby(_release.Profiles, _results, active.Id) is not { } standby)
                return;

            _lastNetworkCheck = DateTimeOffset.UtcNow;
            if (!ConnectionPolicy.DiscordUnavailable(await Benchmarks.CheckAfterOutageAsync(token))) return;
            await Task.Delay(TimeSpan.FromSeconds(5), token);
            if (!ConnectionPolicy.DiscordUnavailable(await Benchmarks.CheckAfterOutageAsync(token))) return;
            if (token.IsCancellationRequested || !CanReviewNetwork() || _engine.Active != active ||
                network != Benchmarks.NetworkKey()) return;

            // Release our check before RunAsync cancels outstanding checks on user interaction.
            _networkCheck = null;
            _lastSwitch = DateTimeOffset.UtcNow;
            _windows.Log($"После восстановления сети Discord дважды недоступен. {active.Name} → {standby.Name}.");
            await RunAsync(ct => ConnectAsync(standby, manual: false, ct));
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
        catch (Exception ex) { _windows.Log($"Проверка после сбоя сети: {ex.Message}"); }
        finally
        {
            if (_networkCheck == check) _networkCheck = null;
            check.Dispose();
        }
    }

    private void HandleWinwsExit()
    {
        if (_exiting || _activity is not null)
            return;

        var profile = _engine.Active;
        var release = _engine.ActiveRelease;
        if (_engine.ReapExited() is not { } error)
            return;

        _windows.Log($"Завершение Winws · {profile?.Name} · Flowseal {release?.Tag}. {error}");
        _networkCheck?.Cancel();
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
