using System.Text;

namespace VisualComputerUse.Windows;

internal sealed class TextExpectation
{
    private readonly string line;

    internal TextExpectation(string text)
    {
        line = Normalize(text);
        if (text.Length is < 2 or > 128 || line.Length < 2 || text.IndexOfAny(['\n','\r','\u0085','\u2028','\u2029']) >= 0)
            throw new VisualComputerUseException("wait_for_text requires a single non-empty line of 2–128 characters.");
    }

    private static string Normalize(string text) =>
        string.Join(" ", text.Normalize(NormalizationForm.FormKC).Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));

    internal bool Matches(string candidate) => Normalize(candidate) == line;
    internal bool UsesChinese => line.Any(c => c is >= '\u3400' and <= '\u9fff');
}

internal sealed class TextResponseMonitor(int minimumMs, byte[]? baseline = null)
{
    private byte[]? previousMatch;
    private int matchTime;
    private int count;

    internal VisualResponse? Observe(byte[] sample, bool? visible, int elapsedMs)
    {
        count++;
        if (visible is null) return new("text_unavailable", count, elapsedMs);
        var matched = visible == true && (baseline is null || ResponseMonitor.Differs(sample, baseline));
        if (matched && previousMatch is not null && !ResponseMonitor.Differs(sample, previousMatch) &&
            elapsedMs - matchTime >= 100 && elapsedMs >= minimumMs)
            return new("text_visible", count, elapsedMs);
        if (elapsedMs >= Math.Max(3000, minimumMs + 1000) || count >= 28)
            return new("text_pending", count, elapsedMs);
        previousMatch = matched ? sample : null;
        matchTime = elapsedMs;
        return null;
    }
}
