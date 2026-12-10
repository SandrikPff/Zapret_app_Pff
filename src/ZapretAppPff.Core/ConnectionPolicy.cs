namespace ZapretAppPff.Core;

public static class ConnectionPolicy
{
    public static bool CanTestInBackground(bool strategyActive, bool retryQueued, bool rankingFresh, bool autoConnectPending) =>
        !strategyActive && (retryQueued || !rankingFresh || autoConnectPending);

    public static bool CanRestartAfterExit(DateTimeOffset now, DateTimeOffset lastRestart) =>
        now - lastRestart >= TimeSpan.FromMinutes(2);
}
