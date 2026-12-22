using System.Runtime.InteropServices.WindowsRuntime;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using Windows.Globalization;
using Windows.Graphics.Imaging;
using Windows.Media.Ocr;

namespace VisualComputerUse.Windows;

internal sealed class ReceiptRecognition(TextExpectation expected)
{
    private OcrEngine? engine;
    private static readonly SemaphoreSlim Slot = new(1, 1);

    internal async Task<bool?> IsVisibleAsync(BitmapSource source)
    {
        // RawFrame freezes the source. Never queue extra screenshots if the
        // first native recognition outlives the wait budget.
        if (!Slot.Wait(0)) return null;
        try
        {
            return await Task.Run(async () =>
            {
                try { return await RecognizeAsync(source); }
                finally { Slot.Release(); }
            }).WaitAsync(TimeSpan.FromMilliseconds(1500));
        }
        catch (TimeoutException) { return null; }
    }

    private async Task<bool?> RecognizeAsync(BitmapSource source)
    {
        try
        {
            engine ??= OcrEngine.TryCreateFromLanguage(new Language(expected.UsesChinese ? "zh-Hans" : "en-US"));
            if (engine is null) return null;
            var scale = (double)OcrEngine.MaxImageDimension / Math.Max(source.PixelWidth, source.PixelHeight);
            if (scale < 1)
                source = new TransformedBitmap(source, new ScaleTransform(scale, scale));
            if (source.Format != PixelFormats.Bgra32)
                source = new FormatConvertedBitmap(source, PixelFormats.Bgra32, null, 0);
            var stride = checked(source.PixelWidth * 4);
            var bytes = new byte[checked(stride * source.PixelHeight)];
            source.CopyPixels(bytes, stride, 0);
            using var bitmap = SoftwareBitmap.CreateCopyFromBuffer(
                bytes.AsBuffer(), BitmapPixelFormat.Bgra8, source.PixelWidth, source.PixelHeight, BitmapAlphaMode.Ignore);
            var result = await engine.RecognizeAsync(bitmap);
            return result.Lines.Any(line => expected.Matches(line.Text));
        }
        catch (Exception e) when (e is not OutOfMemoryException)
        {
            // Missing OCR language packs or unavailable OS services cannot authorize input.
            return null;
        }
    }
}
