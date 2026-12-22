using System.Diagnostics;

namespace VisualComputerUse.Windows;

// Use one monotonic timeline for every sample, including time spent drawing.
// Only the overlay may skip late samples. Wheel events must preserve the full delta.
internal readonly struct MotionSchedule(double seconds, int count)
{
    private readonly long start = Stopwatch.GetTimestamp();
    private readonly double stepMs = Math.Clamp(seconds, 0, 3) * 1000 / (count - 1);

    private double RemainingMs(int index) =>
        stepMs * index - Stopwatch.GetElapsedTime(start).TotalMilliseconds;

    internal bool IsDue(int index) => RemainingMs(index) <= 0;

    internal Task WaitForStepAsync(int index)
    {
        var remaining = RemainingMs(index);
        return remaining > 0 ? Task.Delay((int)Math.Ceiling(remaining)) : Task.CompletedTask;
    }
}
