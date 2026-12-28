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
        probes[0].Status != "Ошибка DNS" && probes[1].Status != "Ошибка DNS";

    public static Profile? Standby(IEnumerable<Profile> profiles, IReadOnlyDictionary<string, ProfileResult> results,
        string activeId) =>
        Benchmarks.Sort(profiles, results).FirstOrDefault(profile => profile.Id != activeId &&
            results.GetValueOrDefault(profile.Id) is { Measured: true } result &&
            result.Ports.Any(port => port.Passed && port.Endpoint == "gateway.discord.gg:443") &&
            result.Ports.Any(port => port.Passed && port.Endpoint == "discord.com:443"));
}
