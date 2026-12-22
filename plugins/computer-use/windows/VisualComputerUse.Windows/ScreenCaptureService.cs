using System.Diagnostics;
using System.IO;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;

namespace VisualComputerUse.Windows;

internal sealed class ScreenCaptureService(Dispatcher dispatcher)
{
    private ClickTarget? clickTarget;
    private sealed record PendingReceipt(DisplayDto Display, RectDto Region, TextExpectation Text, int ProcessId, byte[] Baseline);
    private PendingReceipt? pendingReceipt;

    internal void ClearClickTarget() => clickTarget = null;

    internal Task<CapturedObservation> CaptureAsync(
        ObservationOptions options,
        PointDto cursor,
        IReadOnlyList<PointDto> trail,
        IReadOnlyList<DisplayDto> displays,
        Func<ActiveApplicationDto> activeApplication,
        string name,
        bool recheck,
        int settleMs,
        Func<Task>? action) =>
        dispatcher.InvokeAsync(() => CaptureOnDispatcherAsync(
            options, cursor, trail, displays, activeApplication, name, recheck, settleMs, action)).Task.Unwrap();

    private async Task<CapturedObservation> CaptureOnDispatcherAsync(
        ObservationOptions options,
        PointDto cursor,
        IReadOnlyList<PointDto> trail,
        IReadOnlyList<DisplayDto> displays,
        Func<ActiveApplicationDto> activeApplication,
        string name,
        bool recheck,
        int settleMs,
        Func<Task>? action)
    {
        var pending = name == "observe_screen" ? pendingReceipt : null;
        var expected = options.WaitForText ?? pending?.Text;
        var recognition = expected is null ? null : new ReceiptRecognition(expected);
        if (pending is not null)
        {
            if ((options.DisplayId is not null && options.DisplayId != pending.Display.Id) ||
                (options.Region is not null && options.Region != pending.Region))
                throw new VisualComputerUseException("Omit region and display_id to recheck the original receipt area.");
            if (!displays.Contains(pending.Display))
                throw new VisualComputerUseException("The display layout changed. Restore it before verifying the pending receipt.");
            options = options with { DisplayId = pending.Display.Id, Region = pending.Region };
        }
        var selected = SelectDisplay(options, cursor, displays);
        var region = options.Region ?? selected.Frame;
        if (!selected.Frame.Contains(region))
            throw new VisualComputerUseException("region must be fully contained within one active display.");

        var sourceWidth = checked((int)Math.Round(region.Width));
        var sourceHeight = checked((int)Math.Round(region.Height));
        if (sourceWidth <= 0 || sourceHeight <= 0)
            throw new VisualComputerUseException("region width and height must be greater than zero.");

        var targetWidth = options.MaxImageWidth > 0
            ? Math.Min(options.MaxImageWidth, sourceWidth)
            : sourceWidth;
        var targetHeight = Math.Max(1, (int)Math.Round(region.Height * targetWidth / region.Width));
        BitmapSource RawFrame() =>
            CaptureBitmap((int)Math.Round(region.X), (int)Math.Round(region.Y), sourceWidth, sourceHeight);

        VisualResponse? response = null;
        ResponseMonitor? monitor = recheck ? ResponseMonitor.Recheck() : null;
        BitmapSource source;
        if (action is not null)
        {
            var target = clickTarget;
            ClearClickTarget();
            var before = RawFrame();
            if (recognition is not null)
            {
                var present = await recognition.IsVisibleAsync(before);
                if (present is null)
                    throw new VisualComputerUseException("Input not sent. Local text recognition is unavailable.");
                if (present == true)
                    throw new VisualComputerUseException("Input not sent. The requested line was already visible. Inspect the existing outcome.");
                var latest = RawFrame();
                if (ResponseMonitor.Differs(Sample(latest), Sample(before)))
                    throw new VisualComputerUseException("Input not sent. The screen changed during text recognition. Call observe_screen.");
                before = latest;
            }
            var baseline = Sample(before);
            monitor = new ResponseMonitor(baseline, settleMs);
            if (name == "click")
            {
                var current = TargetAt(before, selected, region, cursor, activeApplication().ProcessIdentifier);
                if (target is null || !target.Matches(current) || !DisplayService.GetDisplays().Contains(selected))
                    throw new VisualComputerUseException(
                        "Click not sent. The verified target is missing or changed. Call observe_screen, then move_mouse and verify the new target.");
            }
            PendingReceipt? receiptToWatch = null;
            if (expected is not null)
            {
                var pid = activeApplication().ProcessIdentifier
                    ?? throw new VisualComputerUseException("Input not sent. Verify the foreground application.");
                receiptToWatch = new(selected, region, expected, pid, baseline);
            }
            await action();
            pendingReceipt = receiptToWatch;
        }
        if (recognition is not null)
        {
            var textMonitor = new TextResponseMonitor(settleMs, pendingReceipt?.Baseline);
            var timer = Stopwatch.StartNew();
            await Task.Delay(Math.Max(0, settleMs - 120));
            while (true)
            {
                var candidate = RawFrame();
                var visible = await recognition.IsVisibleAsync(candidate);
                source = RawFrame();
                var sample = Sample(source);
                if (visible == true && ResponseMonitor.Differs(Sample(candidate), sample))
                    visible = false;
                response = textMonitor.Observe(sample, visible, (int)timer.ElapsedMilliseconds);
                if (response is not null) break;
                await Task.Delay(120);
            }
        }
        else if (monitor is not null)
        {
            var timer = Stopwatch.StartNew();
            await Task.Delay(monitor.FirstDelayMs);
            while (true)
            {
                source = RawFrame();
                response = monitor.Observe(Sample(source), (int)timer.ElapsedMilliseconds);
                if (response is not null) break;
                await Task.Delay(50);
            }
        }
        else
        {
            source = RawFrame();
        }
        var capturedAt = DateTimeOffset.UtcNow.ToString("O");
        if (!DisplayService.GetDisplays().Contains(selected))
            throw new VisualComputerUseException("Display changed. Call observe_screen before continuing.");
        var foreground = activeApplication();
        if (pendingReceipt is not null && response?.State == "text_visible" &&
            pendingReceipt.ProcessId != foreground.ProcessIdentifier)
            response = response with { State = "text_pending" };
        var rendered = Render(source, targetWidth, targetHeight, cursor, trail, region);
        var encoded = Encode(rendered, options.Format, options.JpegQuality);
        var cursorPixel = region.Contains(cursor)
            ? new PointDto(
                (cursor.X - region.X) * targetWidth / region.Width,
                (cursor.Y - region.Y) * targetHeight / region.Height)
            : null;

        if (response?.State == "text_visible") pendingReceipt = null;
        if (name == "move_mouse")
            clickTarget = TargetAt(source, selected, region, cursor, foreground.ProcessIdentifier);
        var metadata = new ObservationDto(
            CoordinateSystem: "Global Windows desktop pixels and screenshot pixels use a top-left origin; x grows right and y grows down. Global coordinates may be negative on displays left of or above the primary display. globalX = captureRegionGlobal.x + imageX * globalPointsPerScreenshotPixelX and globalY = captureRegionGlobal.y + imageY * globalPointsPerScreenshotPixelY. click uses virtualCursorGlobal.",
            ActiveApplication: foreground,
            GlobalDesktopBounds: DisplayService.DesktopBounds(displays),
            SelectedDisplay: selected,
            Displays: displays,
            CaptureRegionGlobal: region,
            VirtualCursorGlobal: cursor,
            CursorScreenshotPixel: cursorPixel,
            VirtualCursorIsInCaptureRegion: region.Contains(cursor),
            CursorVisualization: region.Contains(cursor) ? "ai-orbit-reticle-with-cyan-hotspot" : "offscreen-edge-indicator",
            ScreenshotPixelWidth: targetWidth,
            ScreenshotPixelHeight: targetHeight,
            GlobalPointsPerScreenshotPixelX: region.Width / targetWidth,
            GlobalPointsPerScreenshotPixelY: region.Height / targetHeight,
            ImageFormat: options.Format == ScreenshotFormat.Png ? "png" : "jpeg",
            EncodedByteCount: encoded.Length,
            CursorMarkerIncluded: true,
            CapturedAt: capturedAt,
            VisualResponse: response);

        return new CapturedObservation(
            metadata,
            encoded,
            options.Format == ScreenshotFormat.Png ? "image/png" : "image/jpeg");
    }

    private static ClickTarget TargetAt(
        BitmapSource raw, DisplayDto display, RectDto region, PointDto cursor, int? processId)
    {
        if (!region.Contains(cursor))
            throw new VisualComputerUseException("The virtual cursor is outside this screenshot.");
        var originX = (int)Math.Round(region.X);
        var originY = (int)Math.Round(region.Y);
        var x = (int)Math.Round(cursor.X) - originX;
        var y = (int)Math.Round(cursor.Y) - originY;
        var left = Math.Max(0, x - 20);
        var top = Math.Max(0, y - 20);
        var width = Math.Min(raw.PixelWidth, x + 20) - left;
        var height = Math.Min(raw.PixelHeight, y + 20) - top;
        var patch = new CroppedBitmap(raw, new Int32Rect(left, top, width, height));
        return new ClickTarget(display, cursor, processId,
            new RectDto(left + originX, top + originY, width, height), Sample(patch, 20));
    }

    private static byte[] Sample(BitmapSource raw, int maxSide = 320)
    {
        var scale = Math.Min(1.0, (double)maxSide / Math.Max(raw.PixelWidth, raw.PixelHeight));
        BitmapSource image = raw;
        if (scale < 1)
            image = new TransformedBitmap(raw, new ScaleTransform(
                Math.Max(scale, 1.0 / raw.PixelWidth), Math.Max(scale, 1.0 / raw.PixelHeight)));
        if (image.Format != PixelFormats.Bgr32)
            image = new FormatConvertedBitmap(image, PixelFormats.Bgr32, null, 0);
        var stride = checked(image.PixelWidth * 4);
        var bytes = new byte[checked(stride * image.PixelHeight)];
        image.CopyPixels(bytes, stride, 0);
        return bytes;
    }

    private static DisplayDto SelectDisplay(
        ObservationOptions options,
        PointDto cursor,
        IReadOnlyList<DisplayDto> displays)
    {
        if (options.DisplayId is not null)
            return displays.FirstOrDefault(display => string.Equals(display.Id, options.DisplayId, StringComparison.OrdinalIgnoreCase))
                ?? throw new VisualComputerUseException($"No active display has id '{options.DisplayId}'.");
        var requestedRegion = options.Region;
        if (requestedRegion is not null)
            return displays.FirstOrDefault(display => display.Frame.Contains(requestedRegion))
                ?? throw new VisualComputerUseException("region must be fully contained within one active display.");
        return displays.FirstOrDefault(display => display.Frame.Contains(cursor))
            ?? displays.FirstOrDefault(display => display.IsPrimary)
            ?? displays.First();
    }

    private static BitmapSource CaptureBitmap(int x, int y, int width, int height)
    {
        var screenDc = NativeMethods.GetDC(0);
        if (screenDc == 0)
            throw new VisualComputerUseException("Could not open the Windows desktop device context.");
        var memoryDc = NativeMethods.CreateCompatibleDC(screenDc);
        if (memoryDc == 0)
        {
            NativeMethods.ReleaseDC(0, screenDc);
            throw new VisualComputerUseException("Could not create the Windows screen capture context.");
        }
        var bitmap = NativeMethods.CreateCompatibleBitmap(screenDc, width, height);
        if (bitmap == 0)
        {
            NativeMethods.DeleteDC(memoryDc);
            NativeMethods.ReleaseDC(0, screenDc);
            throw new VisualComputerUseException("Could not allocate the Windows screen capture surface.");
        }

        var previous = NativeMethods.SelectObject(memoryDc, bitmap);
        try
        {
            if (!NativeMethods.BitBlt(
                    memoryDc, 0, 0, width, height, screenDc, x, y,
                    NativeMethods.SrcCopy | NativeMethods.CaptureBlt))
                throw new VisualComputerUseException("Could not capture the requested Windows screen region.");

            var source = Imaging.CreateBitmapSourceFromHBitmap(
                bitmap,
                0,
                Int32Rect.Empty,
                BitmapSizeOptions.FromEmptyOptions());
            source.Freeze();
            return source;
        }
        finally
        {
            if (previous != 0)
                NativeMethods.SelectObject(memoryDc, previous);
            NativeMethods.DeleteObject(bitmap);
            NativeMethods.DeleteDC(memoryDc);
            NativeMethods.ReleaseDC(0, screenDc);
        }
    }

    private static BitmapSource Render(
        BitmapSource source,
        int width,
        int height,
        PointDto cursor,
        IReadOnlyList<PointDto> trail,
        RectDto region)
    {
        var visual = new DrawingVisual();
        using (var context = visual.RenderOpen())
        {
            context.DrawImage(source, new Rect(0, 0, width, height));
            var scaleX = width / region.Width;
            var scaleY = height / region.Height;
            var visibleTrail = trail
                .Where(region.Contains)
                .Select(point => new Point((point.X - region.X) * scaleX, (point.Y - region.Y) * scaleY))
                .ToArray();
            CursorArtwork.DrawTrail(context, visibleTrail);

            if (region.Contains(cursor))
            {
                CursorArtwork.DrawPointer(
                    context,
                    new Point((cursor.X - region.X) * scaleX, (cursor.Y - region.Y) * scaleY),
                    Math.Max(23, Math.Min(width, height) * 0.032));
            }
            else
            {
                var projectedX = (cursor.X - region.X) * scaleX;
                var projectedY = (cursor.Y - region.Y) * scaleY;
                var margin = Math.Max(24, Math.Min(width, height) * 0.04);
                var indicator = new Point(
                    Math.Clamp(projectedX, margin, width - margin),
                    Math.Clamp(projectedY, margin, height - margin));
                var angle = Math.Atan2(projectedY - indicator.Y, projectedX - indicator.X);
                CursorArtwork.DrawOffscreenIndicator(context, indicator, angle, Math.Max(12, margin * 0.48));
            }
        }

        var rendered = new RenderTargetBitmap(width, height, 96, 96, PixelFormats.Pbgra32);
        rendered.Render(visual);
        rendered.Freeze();
        return rendered;
    }

    private static byte[] Encode(BitmapSource source, ScreenshotFormat format, double jpegQuality)
    {
        BitmapEncoder encoder;
        if (format == ScreenshotFormat.Png)
        {
            encoder = new PngBitmapEncoder();
        }
        else
        {
            encoder = new JpegBitmapEncoder
            {
                QualityLevel = (int)Math.Round(Math.Clamp(jpegQuality, 0.1, 1) * 100)
            };
        }
        encoder.Frames.Add(BitmapFrame.Create(source));
        using var stream = new MemoryStream();
        encoder.Save(stream);
        return stream.ToArray();
    }
}
