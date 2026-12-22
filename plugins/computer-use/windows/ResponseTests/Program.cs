using System.Text.Json.Nodes;
using VisualComputerUse.Windows;

static void Check(bool condition, string message)
{
    if (!condition) throw new InvalidOperationException(message);
}

static JsonNode Response(JsonObject result, string expected)
{
    Check(!result["isError"]!.GetValue<bool>(), "Unexpected tool error");
    Check(result["content"]!.AsArray().Count == 2, "Expected one summary and one final image");
    var response = result["structuredContent"]!["visualResponse"]!;
    Check(response["state"]!.GetValue<string>() == expected, $"Expected {expected}, saw {response}");
    return response;
}

var desktop = new ComputerController();
var service = new McpService(desktop);
foreach (var expected in new[] { "unchanged", "unstable", "changed_stable" })
{
    desktop.Frames = expected;
    var before = desktop.Inputs;
    var result = await service.CallToolAsync("click", new());
    Response(result, expected);
    Check(desktop.Inputs == before + 1, "Exactly one click must be sent");
    if (expected != "changed_stable")
    {
        Check(result["content"]![0]!["text"]!.GetValue<string>().Contains("Do not repeat"), "Missing warning");
        foreach (var name in new[] { "type_text", "click", "key_press", "scroll", "activate_application" })
        {
            var attempt = await service.CallToolAsync(name, new() { ["text"] = "test", ["capture_after"] = false });
            Check(attempt["isError"]!.GetValue<bool>() &&
                attempt["content"]![0]!["text"]!.GetValue<string>().Contains("observe_screen"), $"Guard failed for {name}");
        }

        desktop.Frames = "unstable";
        Response(await service.CallToolAsync("observe_screen", new()), "unstable");
        var denied = await service.CallToolAsync("click", new());
        Check(denied["isError"]!.GetValue<bool>(), "An unstable recheck allowed another click");

        desktop.Frames = "changed_stable";
        var stable = Response(await service.CallToolAsync("observe_screen", new()), "observed_stable");
        Check(stable["elapsedMS"]!.GetValue<int>() >= 700, "Recheck ignored a late update");
        Check(desktop.Inputs == before + 1, "Recheck or blocked action sent input");
    }
    Console.WriteLine($"PASS {expected}");
}

var display = ComputerController.Display;
var target = new ClickTarget(display, new(10, 10), 1, display.Frame, new byte[16]);
Check(!target.Matches(target with { ProcessId = 2 }), "Changed foreground process");
Check(!target.Matches(target with { Sample = Enumerable.Repeat((byte)100, 16).ToArray() }), "Changed hotspot");
var fade = new ResponseMonitor(new byte[16], 0);
var faint = Enumerable.Repeat((byte)8, 16).ToArray();
var changed = Enumerable.Repeat((byte)16, 16).ToArray();
Check(fade.Observe(faint, 50) is null && fade.Observe(changed, 150) is null &&
    fade.Observe(changed, 250)?.State == "changed_stable", "Quiet time started on the old frame");
Console.WriteLine("PASS target checks and gradual transition");

foreach (var capture in new[] { false, true })
{
    var app = new ComputerController { Frames = "changed_stable" };
    var keyboard = new McpService(app);
    JsonObject TextArgs() => new() { ["text"] = "test", ["capture_after"] = capture, ["settle_ms"] = 0 };
    var blind = await keyboard.CallToolAsync("type_text", TextArgs());
    Check(blind["isError"]!.GetValue<bool>() && app.Inputs == 0, "Typing without an observation");
    Response(await keyboard.CallToolAsync("observe_screen", new()), "observed_stable");
    app.ProcessId = 2;
    var denied = await keyboard.CallToolAsync("key_press", new()
    {
        ["keys"] = new JsonArray("enter"), ["capture_after"] = capture
    });
    Check(denied["isError"]!.GetValue<bool>() && app.Inputs == 0 &&
        denied["content"]![0]!["text"]!.GetValue<string>().Contains("Keyboard input not sent"),
        "Keyboard input should stop on a foreground switch");
    Response(await keyboard.CallToolAsync("observe_screen", new()), "observed_stable");
    var sent = await keyboard.CallToolAsync("type_text", TextArgs());
    Check(!sent["isError"]!.GetValue<bool>() && app.Inputs == 1, "Typing after a fresh observation");
    Console.WriteLine($"PASS keyboard foreground check with capture_after={capture}");
}

var expectedLine = new TextExpectation("提交成功");
Check(expectedLine.Matches(" 提交成功 ") && !expectedLine.Matches("未提交成功"), "Require an exact line");
var text = new TextResponseMonitor(250, faint);
Check(text.Observe(faint, true, 150) is null && text.Observe(faint, true, 400) is null, "Unchanged image");
var receipt = Enumerable.Repeat((byte)255, 16).ToArray();
Check(text.Observe(changed, false, 900) is null && text.Observe(receipt, true, 1200) is null &&
    text.Observe(changed, false, 1400) is null && text.Observe(receipt, true, 1600) is null &&
    text.Observe(receipt, true, 1800)?.State == "text_visible", "Wait through a static loader and a flash");
Check(new TextResponseMonitor(0).Observe(receipt, null, 200)?.State == "text_unavailable", "OCR failure");
var desk = new ComputerController { Frames = "text_pending" };
var receipts = new McpService(desk);
foreach (var argsForClick in new JsonObject[] { new() { ["wait_for_text"] = " " }, new() { ["wait_for_text"] = 12 } })
{
    var invalid = await receipts.CallToolAsync("click", argsForClick);
    Check(invalid["isError"]!.GetValue<bool>() && desk.Inputs == 0, "Invalid receipt sent input");
}
var skipped = await receipts.CallToolAsync("type_text", new()
{
    ["capture_after"] = false, ["wait_for_text"] = "Done", ["text"] = "test"
});
Check(skipped["isError"]!.GetValue<bool>() && desk.Inputs == 0, "Receipt wait bypassed by capture_after");
Response(await receipts.CallToolAsync("click", new() { ["wait_for_text"] = "Done" }), "text_pending");
Response(await receipts.CallToolAsync("observe_screen", new()), "text_pending");
var blocked = await receipts.CallToolAsync("click", new());
Check(blocked["isError"]!.GetValue<bool>() && desk.Inputs == 1, "Missing receipt did not block another input");
desk.Frames = "text_visible";
Response(await receipts.CallToolAsync("observe_screen", new()), "text_visible");
Check(desk.Inputs == 1, "Read-only receipt check repeated the click");
desk.Frames = "changed_stable";
Response(await receipts.CallToolAsync("click", new()), "changed_stable");
Console.WriteLine("PASS receipt wait, invalid arguments, timeout and recovery");

namespace VisualComputerUse.Windows
{
    // Substitute only the OS boundary. Use the actual MCP service, monitor and result serialization.
    internal sealed class ComputerController
    {
        internal int Inputs;
        internal int ProcessId = 1;
        internal string Frames = "";
        internal static readonly DisplayDto Display = new("01", true, "test", new(0, 0, 100, 100), 100, 100, 1, 1);

        internal async Task<CapturedObservation> ObserveAsync(
            ObservationOptions options, string name, bool recheck, int settleMs, Func<Task>? action)
        {
            VisualResponse? response = null;
            if (Frames.StartsWith("text_"))
            {
                if (action is not null) await action();
                var textMonitor = new TextResponseMonitor(settleMs);
                for (var t = 0; t <= 3000 && response is null; t += 150)
                    response = textMonitor.Observe(new byte[64], Frames == "text_visible", t);
            }
            else if (action is not null || recheck)
            {
                var monitor = recheck ? ResponseMonitor.Recheck() : new ResponseMonitor(new byte[64], settleMs);
                if (action is not null) await action();
                for (var ms = monitor.FirstDelayMs; ms <= 1500 && response is null; ms += 50)
                {
                    var intensity = Frames switch
                    {
                        "unchanged" => 0,
                        "unstable" => ms % 100 == 0 ? 255 : 0,
                        _ => ms < 400 ? 0 : ms < 480 ? 80 : 255
                    };
                    response = monitor.Observe(Enumerable.Repeat((byte)intensity, 64).ToArray(), ms);
                }
            }
            return new(new("test", ActiveApplication(), Display.Frame, Display, [Display], Display.Frame,
                new(10, 10), new(10, 10), true, "", 100, 100, 1, 1, "jpeg", 2, true, "", response),
                [0, 1], "image/jpeg");
        }

        internal Task ClickAsync(string button, int count, double interval)
        {
            Inputs++;
            return Task.CompletedTask;
        }

        internal void TypeText(string text) => Inputs++;
        internal void PressKeys(IReadOnlyList<string> keys) => Inputs++;
        internal PointDto CurrentVirtualCursor() => new(10, 10);
        internal ActiveApplicationDto ActiveApplication() => new("test", "test", ProcessId, "test");
        internal Task ScrollAsync(int x, int y, double duration, int steps) => throw new NotSupportedException();
        internal Task ActivateApplicationAsync(string name) => throw new NotSupportedException();
        internal Task MoveVirtualCursorAsync(PointDto target, double duration, int steps) => throw new NotSupportedException();
        internal PermissionDto CheckPermissions() => throw new NotSupportedException();
        internal Task<PermissionDto> RequestPermissionsAsync() => throw new NotSupportedException();
    }
}
