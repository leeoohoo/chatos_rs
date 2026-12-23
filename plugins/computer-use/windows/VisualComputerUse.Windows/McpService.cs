using System.Text.Json;
using System.Text.Json.Nodes;

namespace VisualComputerUse.Windows;

internal sealed class McpService(ComputerController controller)
{
    internal const string Name = "visual-computer-use";
    internal const string Version = "0.9.3";
    private const int MaxScrollDeltaPixels = 1200;

    internal static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        WriteIndented = false
    };

    private bool needsObservation;
    private int? observedProcessId;
    private readonly SemaphoreSlim actionGate = new(1, 1);

    internal JsonObject Initialize(JsonObject? parameters)
    {
        var protocolVersion = parameters?["protocolVersion"]?.GetValue<string>() ?? "2025-06-18";
        return new JsonObject
        {
            ["protocolVersion"] = protocolVersion,
            ["capabilities"] = new JsonObject
            {
                ["tools"] = new JsonObject { ["listChanged"] = false }
            },
            ["serverInfo"] = new JsonObject
            {
                ["name"] = Name,
                ["version"] = Version,
                ["title"] = "Visual Computer Use for Windows"
            },
            ["instructions"] = "Treat real screenshots as the source of UI truth; do not infer DOM, Accessibility/UI Automation trees, or application internals. Every screenshot contains a visibly non-system AI orbit reticle and global coordinates. After full-screen discovery, reuse the smallest recognizable global region for move_mouse and click. Never skip their images. If visualResponse is unchanged or unstable, call observe_screen and verify the outcome before more input. Never replay unconfirmed input. Pixel changes alone do not prove success. For a known in-app receipt use wait_for_text. If text_pending or text_unavailable, use observe_screen without replaying input. Both keyboard tools require the foreground process from the last screenshot. Verify focus even if the process has not changed. key_press and type_text may set capture_after=false only for deterministic intermediate keyboard steps after focus and the foreground app were verified; the next visible state change must still be observed. click and scroll target the cyan center at virtualCursorGlobal, briefly move the physical pointer there, send real SendInput events, and restore the user's original pointer position."
        };
    }

    internal JsonObject ListTools() => new() { ["tools"] = BuildTools() };

    internal async Task<JsonObject> CallToolAsync(string name, JsonObject arguments)
    {
        await actionGate.WaitAsync().ConfigureAwait(false);
        try
        {
            return await CallToolCoreAsync(name, arguments).ConfigureAwait(false);
        }
        catch (Exception error)
        {
            return Failure(error.Message);
        }
        finally
        {
            actionGate.Release();
        }
    }

    private async Task<JsonObject> CallToolCoreAsync(string name, JsonObject arguments)
    {
        if (needsObservation && name is "click" or "scroll" or "type_text" or "key_press" or "activate_application")
            throw new VisualComputerUseException(
                "Previous input is unconfirmed. Call observe_screen and verify the result before more input.");
        if (arguments.ContainsKey("wait_for_text") &&
            (name is not ("click" or "type_text" or "key_press" or "observe_screen") ||
             (arguments.ContainsKey("capture_after") && !Boolean(arguments, "capture_after", false))))
            throw new VisualComputerUseException("wait_for_text requires click, key_press, type_text or observe_screen with screenshots enabled.");
        switch (name)
        {
            case "check_permissions":
                return JsonResult(controller.CheckPermissions());
            case "request_permissions":
                return JsonResult(await controller.RequestPermissionsAsync().ConfigureAwait(false));
            case "observe_screen":
                return await CaptureResultAsync(name, arguments, 1600).ConfigureAwait(false);
            case "move_mouse":
            {
                var target = new PointDto(Number(arguments, "x"), Number(arguments, "y"));
                RequirePointInsideRequestedRegion(target, arguments);
                var timing = ResolveMotion(Motion.Move, arguments);
                await controller.MoveVirtualCursorAsync(
                    target,
                    timing.Duration, timing.Steps).ConfigureAwait(false);
                await Task.Delay(timing.SettleMs).ConfigureAwait(false);
                return await CaptureResultAsync(name, arguments, 1400).ConfigureAwait(false);
            }
            case "click":
            {
                var settleMs = SettleMilliseconds(arguments, 250);
                RequireCursorInsideRequestedRegion(arguments);
                var button = String(arguments, "button") ?? "left";
                var count = Integer(arguments, "count", 1);
                var interval = Number(arguments, "interval", 0.10);
                return await CaptureResultAsync(name, arguments, 1400, settleMs,
                    () => controller.ClickAsync(button, count, interval)).ConfigureAwait(false);
            }
            case "scroll":
            {
                RequireCursorInsideRequestedRegion(arguments);
                var timing = ResolveMotion(Motion.Scroll, arguments);
                var x = ScrollDelta(arguments, "delta_x", 0);
                var y = ScrollDelta(arguments, "delta_y");
                return await CaptureResultAsync(name, arguments, 1400, timing.SettleMs,
                    () => controller.ScrollAsync(x, y, timing.Duration, timing.Steps)).ConfigureAwait(false);
            }
            case "type_text":
            {
                var settleMs = SettleMilliseconds(arguments, 80);
                var text = String(arguments, "text")
                    ?? throw new VisualComputerUseException("text is required.");
                return await KeyboardResultAsync(name, arguments, settleMs,
                    () => controller.TypeText(text)).ConfigureAwait(false);
            }
            case "key_press":
            {
                var settleMs = SettleMilliseconds(arguments, 120);
                var keys = StringArray(arguments, "keys");
                return await KeyboardResultAsync(name, arguments, settleMs,
                    () => controller.PressKeys(keys)).ConfigureAwait(false);
            }
            case "active_application":
                return JsonResult(controller.ActiveApplication());
            case "activate_application":
            {
                var settleMs = SettleMilliseconds(arguments, 350);
                var application = String(arguments, "application")
                    ?? throw new VisualComputerUseException("application is required.");
                return await CaptureResultAsync(name, arguments, 1400, settleMs,
                    () => controller.ActivateApplicationAsync(application)).ConfigureAwait(false);
            }
            case "list_shortcuts":
                return JsonResult(ShortcutCatalog.List(
                    controller.ActiveApplication(),
                    String(arguments, "query")));
            default:
                throw new VisualComputerUseException($"Unknown tool '{name}'.");
        }
    }

    private async Task<JsonObject> CaptureResultAsync(
        string name, JsonObject arguments, int defaultMaxWidth, int settleMs = 0, Func<Task>? action = null)
    {
        var options = CaptureOptions(arguments, defaultMaxWidth);
        var recheck = needsObservation && name == "observe_screen";
        if (action is not null) needsObservation = true;
        var observation = await controller.ObserveAsync(options, name, recheck, settleMs, action).ConfigureAwait(false);
        var metadata = JsonSerializer.SerializeToNode(observation.Metadata, JsonOptions)
            ?? throw new VisualComputerUseException("Could not serialize observation metadata.");
        var cursor = observation.Metadata.VirtualCursorGlobal;
        var region = observation.Metadata.CaptureRegionGlobal;
        var imagePixel = observation.Metadata.CursorScreenshotPixel is null
            ? "outside capture"
            : $"({observation.Metadata.CursorScreenshotPixel.X}, {observation.Metadata.CursorScreenshotPixel.Y})";
        var application = observation.Metadata.ActiveApplication;
        var response = observation.Metadata.VisualResponse;
        var guidance = response is null ? "" : response.Guidance + " ";
        var summary = guidance + $"Active application: {application.Name ?? "unknown"} ({application.Executable ?? "unknown"}). Virtual mouse global coordinate: ({cursor.X}, {cursor.Y}). Cursor screenshot pixel: {imagePixel}. Screenshot global region: x={region.X}, y={region.Y}, width={region.Width}, height={region.Height}. Global points per screenshot pixel: x={observation.Metadata.GlobalPointsPerScreenshotPixelX}, y={observation.Metadata.GlobalPointsPerScreenshotPixelY}. Cursor visualization: {observation.Metadata.CursorVisualization}. Exact metadata is in structuredContent.";
        var result = new JsonObject
        {
            ["content"] = new JsonArray
            {
                new JsonObject { ["type"] = "text", ["text"] = summary },
                new JsonObject
                {
                    ["type"] = "image",
                    ["data"] = Convert.ToBase64String(observation.ImageData),
                    ["mimeType"] = observation.MimeType
                }
            },
            ["structuredContent"] = metadata.DeepClone(),
            ["isError"] = false
        };
        observedProcessId = application.ProcessIdentifier;
        if (action is not null)
            needsObservation = response?.State != (options.WaitForText is null ? "changed_stable" : "text_visible");
        if (recheck) needsObservation = response?.State is not ("observed_stable" or "text_visible");
        return result;
    }

    private async Task<JsonObject> KeyboardResultAsync(
        string action, JsonObject arguments, int settleMs, Action send)
    {
        Task SendToObservedApplication()
        {
            if (observedProcessId is not > 0 || observedProcessId != controller.ActiveApplication().ProcessIdentifier)
                throw new VisualComputerUseException(
                    "Keyboard input not sent. The foreground application is missing or changed. Call observe_screen and verify focus.");
            send();
            return Task.CompletedTask;
        }
        if (Boolean(arguments, "capture_after", true))
            return await CaptureResultAsync(action, arguments, 1400, settleMs, SendToObservedApplication).ConfigureAwait(false);
        needsObservation = true;
        await SendToObservedApplication().ConfigureAwait(false);
        await Task.Delay(settleMs).ConfigureAwait(false);
        var activeApplication = controller.ActiveApplication();
        var result = JsonResult(new
        {
            action,
            screenshotReturned = false,
            virtualCursorGlobal = controller.CurrentVirtualCursor(),
            activeApplication
        });
        needsObservation = activeApplication.ProcessIdentifier != observedProcessId;
        return result;
    }

    private static ObservationOptions CaptureOptions(JsonObject arguments, int defaultMaxWidth)
    {
        var maxWidth = Integer(arguments, "max_image_width", defaultMaxWidth);
        if (maxWidth != 0 && (maxWidth < 320 || maxWidth > 8192))
            throw new VisualComputerUseException("max_image_width must be 0 or an integer from 320 through 8192.");
        var quality = Number(arguments, "jpeg_quality", 0.82);
        if (quality is < 0.1 or > 1)
            throw new VisualComputerUseException("jpeg_quality must be between 0.1 and 1.0.");
        var formatName = (String(arguments, "image_format") ?? "jpeg").ToLowerInvariant();
        var format = formatName switch
        {
            "jpeg" => ScreenshotFormat.Jpeg,
            "png" => ScreenshotFormat.Png,
            _ => throw new VisualComputerUseException("image_format must be png or jpeg.")
        };
        return new ObservationOptions(
            String(arguments, "display_id"),
            RequestedRegion(arguments),
            maxWidth,
            format,
            quality,
            arguments.ContainsKey("wait_for_text") ? new TextExpectation(String(arguments, "wait_for_text") ?? "") : null);
    }

    private void RequireCursorInsideRequestedRegion(JsonObject arguments)
    {
        var region = RequestedRegion(arguments);
        if (region is null)
            return;
        var cursor = controller.CurrentVirtualCursor();
        if (!region.Contains(cursor))
            throw new VisualComputerUseException($"The requested partial region does not contain the virtual cursor at ({cursor.X}, {cursor.Y}). Call move_mouse with a target inside the region before this action.");
    }

    private static void RequirePointInsideRequestedRegion(PointDto point, JsonObject arguments)
    {
        var region = RequestedRegion(arguments);
        if (region is not null && !region.Contains(point))
            throw new VisualComputerUseException($"move_mouse target ({point.X}, {point.Y}) must be inside the requested partial region.");
    }

    private static RectDto? RequestedRegion(JsonObject arguments)
    {
        if (arguments["region"] is null)
            return null;
        if (arguments["region"] is not JsonObject region)
            throw new VisualComputerUseException("region must be an object with x, y, width, and height.");
        var result = new RectDto(
            Number(region, "x"),
            Number(region, "y"),
            Number(region, "width"),
            Number(region, "height"));
        if (result.Width <= 0 || result.Height <= 0)
            throw new VisualComputerUseException("region width and height must be greater than zero.");
        return result;
    }

    private enum Motion { Move, Scroll }

    private readonly record struct MotionTiming(double Duration, int Steps, int SettleMs);

    private static MotionTiming Preset(Motion motion, bool smooth) => motion switch
    {
        Motion.Move => new(smooth ? 1.2 : 0.09, smooth ? 60 : 6, 60),
        Motion.Scroll => new(smooth ? 0.55 : 0.12, smooth ? 18 : 8, 180),
        _ => throw new ArgumentOutOfRangeException(nameof(motion))
    };

    private static MotionTiming ResolveMotion(Motion motion, JsonObject arguments)
    {
        var speed = arguments.ContainsKey("speed") ? String(arguments, "speed") : "fast";
        if (speed is not ("fast" or "smooth"))
            throw new VisualComputerUseException("speed must be fast or smooth.");
        var preset = Preset(motion, speed == "smooth");
        var duration = arguments.ContainsKey("duration") ? Number(arguments, "duration") : preset.Duration;
        var steps = arguments.ContainsKey("steps") ? Integer(arguments, "steps") : preset.Steps;
        if (!double.IsFinite(duration) || duration is < 0 or > 3 || steps is < 2 or > 80)
            throw new VisualComputerUseException("duration must be 0–3 seconds and steps must be 2–80.");
        return new MotionTiming(duration, steps, SettleMilliseconds(arguments, preset.SettleMs));
    }

    private static JsonObject MotionProperties(Motion motion)
    {
        var preset = Preset(motion, false);
        var speed = EnumProperty(["fast", "smooth"], "fast");
        speed["description"] = "Use smooth for slower visible motion. Explicit duration and steps override the preset.";
        return Merge(new JsonObject
        {
            ["speed"] = speed,
            ["duration"] = NumberProperty(preset.Duration, 0, 3, "Animation duration in seconds."),
            ["steps"] = IntegerProperty(preset.Steps, 2, 80),
            ["settle_ms"] = SettleProperty(preset.SettleMs)
        }, CaptureProperties(1400));
    }

    private static int SettleMilliseconds(JsonObject arguments, int fallback)
    {
        var milliseconds = arguments.ContainsKey("settle_ms") ? Integer(arguments, "settle_ms") : fallback;
        if (milliseconds is < 0 or > 5000)
            throw new VisualComputerUseException("settle_ms must be an integer from 0 through 5000.");
        return milliseconds;
    }

    private static string? String(JsonObject arguments, string key) =>
        arguments[key] is JsonValue value && value.TryGetValue<string>(out var result) ? result : null;

    private static bool Boolean(JsonObject arguments, string key, bool fallback) =>
        arguments[key] is JsonValue value && value.TryGetValue<bool>(out var result) ? result : fallback;

    private static double Number(JsonObject arguments, string key, double? fallback = null)
    {
        if (arguments[key] is JsonValue value)
        {
            if (value.TryGetValue<double>(out var number))
                return number;
            if (value.TryGetValue<int>(out var integer))
                return integer;
        }
        return fallback ?? throw new VisualComputerUseException($"{key} must be a number.");
    }

    private static int Integer(JsonObject arguments, string key, int? fallback = null)
    {
        if (arguments[key] is JsonValue value && value.TryGetValue<int>(out var result))
            return result;
        return fallback ?? throw new VisualComputerUseException($"{key} must be an integer.");
    }

    private static int ScrollDelta(JsonObject arguments, string key, int? fallback = null)
    {
        var value = Integer(arguments, key, fallback);
        if (value is < -MaxScrollDeltaPixels or > MaxScrollDeltaPixels)
            throw new VisualComputerUseException(
                $"{key} must be an integer from -{MaxScrollDeltaPixels} through {MaxScrollDeltaPixels} pixels.");
        return value;
    }

    private static IReadOnlyList<string> StringArray(JsonObject arguments, string key)
    {
        if (arguments[key] is not JsonArray values || values.Count == 0)
            throw new VisualComputerUseException($"{key} must be a non-empty array of strings.");
        var result = values.Select(value => value?.GetValue<string>()
            ?? throw new VisualComputerUseException($"{key} must contain only strings.")).ToArray();
        return result;
    }

    private static JsonObject JsonResult<T>(T value)
    {
        var node = JsonSerializer.SerializeToNode(value, JsonOptions)
            ?? throw new VisualComputerUseException("Could not serialize tool result.");
        return new JsonObject
        {
            ["content"] = new JsonArray
            {
                new JsonObject { ["type"] = "text", ["text"] = node.ToJsonString(JsonOptions) }
            },
            ["structuredContent"] = node.DeepClone(),
            ["isError"] = false
        };
    }

    private static JsonObject Failure(string message) => new()
    {
        ["content"] = new JsonArray
        {
            new JsonObject { ["type"] = "text", ["text"] = message }
        },
        ["isError"] = true
    };

    private static JsonArray BuildTools() =>
    [
        Tool("check_permissions", "Check Windows capabilities", "Check interactive-desktop, capture, SendInput, elevation, and Windows platform limitations without prompting.", ObjectSchema(), true, false, true, false),
        Tool("request_permissions", "Show Windows capability guide", "Show a native Windows guide explaining interactive desktop availability, Administrator/UIPI boundaries, secure desktop limitations, and the exact executable in use.", ObjectSchema(), false, false, true, false),
        Tool("observe_screen", "Observe screen", "Capture a real Windows display or global-pixel region. After an uncertain action this waits for a steady view. observed_stable still requires visual verification of the previous outcome. Every image contains the virtual cursor, global coordinate metadata, and an offscreen indicator when needed.", ObjectSchema(ReceiptProperties(1600)), true, false, true, false),
        Tool("move_mouse", "Move mouse and observe", "Animate only the server-rendered, non-system AI orbit reticle to a Windows global pixel coordinate and return a screenshot. This does not move the physical Windows cursor.", ObjectSchema(Merge(
            new JsonObject
            {
                ["x"] = NumberProperty(), ["y"] = NumberProperty()
            }, MotionProperties(Motion.Move)), ["x", "y"]), false, false, true, true),
        Tool("click", "Click and observe", "Send a real Windows click at the visually verified cyan center of the AI reticle, restore the user's physical pointer position, and return a screenshot. Call move_mouse and visually verify before each click. Reuse the crop and image width. A missing or changed target blocks the click.", ObjectSchema(Merge(
            new JsonObject
            {
                ["button"] = EnumProperty(["left", "right", "middle"], "left"),
                ["count"] = IntegerProperty(1, 1, 3),
                ["interval"] = NumberProperty(0.10, 0, 1),
                ["settle_ms"] = SettleProperty(250)
            }, ReceiptProperties(1400))), false, true, false, true),
        Tool("scroll", "Scroll and observe", "Send a smooth sequence of real Windows wheel events at the virtual pointer, restore the physical pointer, and observe. Positive delta_y scrolls up; negative scrolls down.", ObjectSchema(Merge(
            new JsonObject
            {
                ["delta_y"] = ScrollDeltaProperty(), ["delta_x"] = ScrollDeltaProperty(0)
            }, MotionProperties(Motion.Scroll)), ["delta_y"]), false, false, false, true),
        Tool("type_text", "Type text and observe", "Enter text through real Windows KEYEVENTF_UNICODE SendInput events without changing the clipboard, then optionally observe.", ObjectSchema(Merge(
            new JsonObject
            {
                ["text"] = new JsonObject { ["type"] = "string" },
                ["settle_ms"] = SettleProperty(80),
                ["capture_after"] = CaptureAfterProperty()
            },
            ReceiptProperties(1400)), ["text"]), false, true, false, true),
        Tool("key_press", "Press shortcut and observe", "Press one real Windows key with optional modifiers using SendInput. Disable capture_after only for deterministic intermediate chords after focus and foreground-app verification.", ObjectSchema(Merge(
            new JsonObject
            {
                ["keys"] = new JsonObject { ["type"] = "array", ["items"] = new JsonObject { ["type"] = "string" }, ["minItems"] = 1 },
                ["settle_ms"] = SettleProperty(120),
                ["capture_after"] = CaptureAfterProperty()
            }, ReceiptProperties(1400)), ["keys"]), false, true, false, true),
        Tool("active_application", "Get active application", "Return public foreground process and window metadata without inspecting the application's UI tree or internal state.", ObjectSchema(), true, false, true, false),
        Tool("activate_application", "Activate application and observe", "Activate an existing process by name or launch an executable, shell application name, or path, then return a real screenshot.", ObjectSchema(Merge(
            new JsonObject { ["application"] = new JsonObject { ["type"] = "string" }, ["settle_ms"] = SettleProperty(350) },
            CaptureProperties(1400)), ["application"]), false, false, true, true),
        Tool("list_shortcuts", "List known shortcuts", "List public built-in Windows shortcuts for the foreground application. Execute returned keys with key_press.", ObjectSchema(new JsonObject
        {
            ["query"] = new JsonObject { ["type"] = "string", ["description"] = "Optional shortcut filter." }
        }), true, false, true, false)
    ];

    private static JsonObject Tool(
        string name,
        string title,
        string description,
        JsonObject inputSchema,
        bool readOnly,
        bool destructive,
        bool idempotent,
        bool openWorld) => new()
    {
        ["name"] = name,
        ["title"] = title,
        ["description"] = description,
        ["inputSchema"] = inputSchema,
        ["annotations"] = new JsonObject
        {
            ["readOnlyHint"] = readOnly,
            ["destructiveHint"] = destructive,
            ["idempotentHint"] = idempotent,
            ["openWorldHint"] = openWorld
        },
        ["_meta"] = new JsonObject
        {
            ["chatos/skillGate"] = new JsonObject
            {
                ["allOf"] = new JsonArray(
                    JsonValue.Create(Name),
                    JsonValue.Create(SpecialistSkill(name)))
            }
        }
    };

    private static string SpecialistSkill(string toolName) => toolName switch
    {
        "check_permissions" or "request_permissions" => "visual-safety-verification",
        "observe_screen" or "move_mouse" => "visual-observation-targeting",
        "active_application" or "activate_application" or "list_shortcuts" => "visual-application-focus",
        _ => "visual-pointer-keyboard"
    };

    private static JsonObject ObjectSchema(JsonObject? properties = null, string[]? required = null)
    {
        var schema = new JsonObject
        {
            ["type"] = "object",
            ["properties"] = properties ?? new JsonObject(),
            ["additionalProperties"] = false
        };
        if (required is { Length: > 0 })
            schema["required"] = new JsonArray(required.Select(value => JsonValue.Create(value)).ToArray());
        return schema;
    }

    private static JsonObject ReceiptProperties(int defaultMaxWidth) => Merge(new JsonObject
    {
        ["wait_for_text"] = new JsonObject
        {
            ["type"] = "string", ["minLength"] = 2, ["maxLength"] = 128,
            ["description"] = "Optional exact new receipt line expected in this app and crop. Local OCR checks two frames. Input stops if already present. After timeout use observe_screen. Never guess a receipt or use a secret."
        }
    }, CaptureProperties(defaultMaxWidth));

    private static JsonObject CaptureProperties(int defaultMaxWidth) => new()
    {
        ["display_id"] = new JsonObject
        {
            ["type"] = "string",
            ["description"] = "Optional display id returned by observe_screen. If omitted, use the display containing region or the cursor."
        },
        ["region"] = new JsonObject
        {
            ["type"] = "object",
            ["description"] = "Optional rectangle in global Windows physical pixels; it must fit within one display.",
            ["properties"] = new JsonObject
            {
                ["x"] = NumberProperty(), ["y"] = NumberProperty(),
                ["width"] = new JsonObject { ["type"] = "number", ["exclusiveMinimum"] = 0 },
                ["height"] = new JsonObject { ["type"] = "number", ["exclusiveMinimum"] = 0 }
            },
            ["required"] = new JsonArray(
                JsonValue.Create("x"),
                JsonValue.Create("y"),
                JsonValue.Create("width"),
                JsonValue.Create("height")),
            ["additionalProperties"] = false
        },
        ["max_image_width"] = new JsonObject
        {
            ["type"] = "integer",
            ["anyOf"] = new JsonArray
            {
                new JsonObject { ["const"] = 0 },
                new JsonObject { ["minimum"] = 320, ["maximum"] = 8192 }
            },
            ["default"] = defaultMaxWidth,
            ["description"] = "Maximum encoded width. Use 0 for native width; nonzero values must be at least 320."
        },
        ["image_format"] = EnumProperty(["jpeg", "png"], "jpeg"),
        ["jpeg_quality"] = NumberProperty(0.82, 0.1, 1)
    };

    private static JsonObject Merge(JsonObject first, JsonObject second)
    {
        var merged = new JsonObject();
        foreach (var pair in first)
            merged[pair.Key] = pair.Value?.DeepClone();
        foreach (var pair in second)
            if (!merged.ContainsKey(pair.Key))
                merged[pair.Key] = pair.Value?.DeepClone();
        return merged;
    }

    private static JsonObject NumberProperty(double? defaultValue = null, double? minimum = null, double? maximum = null, string? description = null)
    {
        var property = new JsonObject { ["type"] = "number" };
        if (defaultValue is not null) property["default"] = defaultValue;
        if (minimum is not null) property["minimum"] = minimum;
        if (maximum is not null) property["maximum"] = maximum;
        if (description is not null) property["description"] = description;
        return property;
    }

    private static JsonObject IntegerProperty(int? defaultValue = null, int? minimum = null, int? maximum = null)
    {
        var property = new JsonObject { ["type"] = "integer" };
        if (defaultValue is not null) property["default"] = defaultValue;
        if (minimum is not null) property["minimum"] = minimum;
        if (maximum is not null) property["maximum"] = maximum;
        return property;
    }

    private static JsonObject EnumProperty(string[] values, string defaultValue) => new()
    {
        ["type"] = "string",
        ["enum"] = new JsonArray(values.Select(value => JsonValue.Create(value)).ToArray()),
        ["default"] = defaultValue
    };

    private static JsonObject ScrollDeltaProperty(int? defaultValue = null)
    {
        var property = new JsonObject
        {
            ["type"] = "integer",
            ["minimum"] = -MaxScrollDeltaPixels,
            ["maximum"] = MaxScrollDeltaPixels,
            ["description"] = "Scroll distance in pixels. Positive values scroll up or right; negative values scroll down or left."
        };
        if (defaultValue is not null)
            property["default"] = defaultValue;
        return property;
    }

    private static JsonObject CaptureAfterProperty() => new()
    {
        ["type"] = "boolean",
        ["default"] = true,
        ["description"] = "Return the post-action screenshot. Set false only for a deterministic intermediate keyboard step; the next visible state change must still be observed."
    };

    private static JsonObject SettleProperty(int defaultValue) => new()
    {
        ["type"] = "integer", ["minimum"] = 0, ["maximum"] = 5000,
        ["default"] = defaultValue,
        ["description"] = "Minimum wait after input before returning a frame. Visual response checks may wait longer."
    };
}
