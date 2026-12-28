namespace ZapretAppPff.Core;

public static class ConnectionPolicy
{
    // A saved name is a catalog key only. Never treat it as a file or a command.
    public static Profile? ManualChoice(IReadOnlyList<Profile> profiles, string? id) =>
        profiles.FirstOrDefault(profile => string.Equals(profile.Id, id, StringComparison.OrdinalIgnoreCase));

    public static bool NeedsStartupTest(bool enabled, bool strategyActive, Profile? manual, Profile? best) =>
        enabled && !strategyActive && manual is null && best is null;

    public static bool CanRestartAfterExit(DateTimeOffset now, DateTimeOffset lastRestart) =>
        now - lastRestart >= TimeSpan.FromMinutes(2);

    public static bool CanSwitch(bool autoRecover, bool autoConnect, bool manual, DateTimeOffset now,
        DateTimeOffset lastSwitch) =>
        autoRecover && autoConnect && !manual && now - lastSwitch >= TimeSpan.FromMinutes(10);

    // One healthy Discord endpoint, a DNS failure, or a wider outage must never cause a switch.
    public static bool DiscordUnavailable(IReadOnlyList<PortResult> probes) =>
        probes.Count == 3 && !probes[0].Passed && !probes[1].Passed && probes[2].Passed &&
        probes.Take(2).All(port => port.Status != "Ошибка DNS" && !port.Status.StartsWith("HTTP 5", StringComparison.Ordinal));

    public static Profile? Standby(IEnumerable<Profile> profiles, IReadOnlyDictionary<string, ProfileResult> results,
        string activeId) =>
        Benchmarks.Sort(profiles, results).FirstOrDefault(profile => profile.Id != activeId &&
            results.GetValueOrDefault(profile.Id) is { Measured: true } result &&
            result.Ports.Any(port => port.Passed && port.Endpoint == "gateway.discord.gg:443") &&
            result.Ports.Any(port => port.Passed && port.Endpoint == "discord.com:443"));
}

// One instance per process, updated under the process output lock. A burst is a
// reason to verify reachability, never a reason to interrupt the engine on its own.
public sealed class DeliveryWatch
{
    private long _start;
    private int _errors;
    private long _quietUntil;

    public bool Observe(string message, long milliseconds)
    {
        if (milliseconds < _quietUntil ||
            !message.Contains("windivert send error", StringComparison.OrdinalIgnoreCase))
            return false;
        if (_errors == 0 || milliseconds - _start > 10_000)
        {
            _start = milliseconds;
            _errors = 0;
        }
        if (++_errors < 3) return false;
        _errors = 0;
        _quietUntil = milliseconds + 120_000;
        return true;
    }
}
