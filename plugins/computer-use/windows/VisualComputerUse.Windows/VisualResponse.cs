using System.Text.Json.Serialization;

namespace VisualComputerUse.Windows;

internal sealed record VisualResponse(string State, int Samples, int ElapsedMS)
{
    [JsonIgnore]
    internal string Guidance => State == "changed_stable"
        ? "Pixels changed and settled. Verify the intended outcome and focus in this image."
        : $"UI response unconfirmed ({State}). Input was already sent. Do not repeat it. Call observe_screen and verify the outcome before further input.";
}

// Match the Swift monitor. A quiet window on the original screen is not a response.
internal sealed class ResponseMonitor(byte[] baseline, int minimumMs)
{
    private byte[]? anchor;
    private int quietSince;
    private int count;

    internal int FirstDelayMs => Math.Max(24, minimumMs - 100);

    internal VisualResponse? Observe(byte[] sample, int elapsedMs)
    {
        count++;
        if (anchor is null || Differs(sample, anchor))
        {
            anchor = sample;
            quietSince = elapsedMs;
        }
        if (elapsedMs < minimumMs) return null;
        var changed = Differs(sample, baseline);
        var quiet = elapsedMs - quietSince >= 100;
        if (changed && quiet)
            return new("changed_stable", count, elapsedMs);
        if (!changed && quiet && elapsedMs >= Math.Max(650, minimumMs + 100))
            return new("unchanged", count, elapsedMs);
        if (elapsedMs >= Math.Max(1200, minimumMs + 350) || count >= 28)
            return new("unstable", count, elapsedMs);
        return null;
    }

    private static bool Differs(byte[] current, byte[] previous)
    {
        if (current.Length != previous.Length) return true;
        var changed = 0;
        for (var i = 0; i < current.Length; i += 4)
        {
            if (Math.Abs(current[i] - previous[i]) > 12 ||
                Math.Abs(current[i + 1] - previous[i + 1]) > 12 ||
                Math.Abs(current[i + 2] - previous[i + 2]) > 12)
            {
                if (++changed >= 2) return true;
            }
        }
        return false;
    }
}
