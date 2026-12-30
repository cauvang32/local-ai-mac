using System;
using System.IO;
using System.IO.Pipes;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using Windows.Data.Pdf;
using Windows.Storage;
using Windows.Storage.Streams;

namespace LocalAI;

public static class Program
{
    public const string SingleInstanceMutexName = @"Local\dev.quocanh.LocalAI.SingleInstance";
    public const string SingleInstancePipeName = "dev.quocanh.LocalAI.IPC";

    [STAThread]
    public static int Main(string[] args)
    {
        // Fast native CLI helper modes invoked by backend.py (zero GUI window)
        if (args.Length >= 4 && string.Equals(args[0], "--render-pdf", StringComparison.OrdinalIgnoreCase))
        {
            return RunRenderPdfCli(args[1], args[2], args[3]);
        }
        if (args.Length >= 3 && string.Equals(args[0], "--normalize-image", StringComparison.OrdinalIgnoreCase))
        {
            return RunNormalizeImageCli(args[1], args[2]);
        }

        // Single-instance check: forward CLI arguments (localai:// URI, Explorer actions, focus) to running instance
        using var mutex = new Mutex(initiallyOwned: true, name: SingleInstanceMutexName, out bool createdNew);
        if (!createdNew)
        {
            ForwardArgsToRunningInstance(args);
            return 0;
        }

        var app = new App(args);
        return app.Run();
    }

    private static int RunRenderPdfCli(string pdfPath, string pageArg, string outPngPath)
    {
        try
        {
            string fullPdf = Path.GetFullPath(pdfPath);
            if (!File.Exists(fullPdf))
            {
                return 1;
            }
            int requestedPage = int.TryParse(pageArg, out int p) ? Math.Max(1, p) : 1;
            uint totalPages = RenderPdfPageAsync(fullPdf, requestedPage, Path.GetFullPath(outPngPath))
                .GetAwaiter()
                .GetResult();
            Console.Out.WriteLine(totalPages);
            Console.Out.Flush();
            return 0;
        }
        catch (Exception ex)
        {
            Console.Error.WriteLine(ex.Message);
            return 1;
        }
    }

    private static async Task<uint> RenderPdfPageAsync(string fullPdfPath, int requestedPage, string outPngPath)
    {
        StorageFile file = await StorageFile.GetFileFromPathAsync(fullPdfPath);
        PdfDocument doc = await PdfDocument.LoadFromFileAsync(file);
        uint totalPages = doc.PageCount;
        if (totalPages == 0)
        {
            throw new InvalidOperationException("PDF has zero pages.");
        }

        uint pageIdx = (uint)Math.Clamp(requestedPage - 1, 0, (int)totalPages - 1);
        using PdfPage page = doc.GetPage(pageIdx);
        var size = page.Size;
        const double maxDim = 1600.0;
        double scale = Math.Min(2.0, maxDim / Math.Max(1.0, Math.Max(size.Width, size.Height)));

        var options = new PdfPageRenderOptions
        {
            DestinationWidth = (uint)Math.Max(1, Math.Round(size.Width * scale)),
            DestinationHeight = (uint)Math.Max(1, Math.Round(size.Height * scale)),
            BackgroundColor = Windows.UI.Color.FromArgb(255, 255, 255, 255),
        };

        using var memStream = new InMemoryRandomAccessStream();
        await page.RenderToStreamAsync(memStream, options);

        string? parentDir = Path.GetDirectoryName(outPngPath);
        if (!string.IsNullOrEmpty(parentDir))
        {
            Directory.CreateDirectory(parentDir);
        }

        using var reader = new DataReader(memStream.GetInputStreamAt(0));
        uint streamSize = (uint)memStream.Size;
        await reader.LoadAsync(streamSize);
        byte[] bytes = new byte[streamSize];
        reader.ReadBytes(bytes);
        await File.WriteAllBytesAsync(outPngPath, bytes);

        return totalPages;
    }

    private static int RunNormalizeImageCli(string inputPath, string outPngPath)
    {
        try
        {
            string fullIn = Path.GetFullPath(inputPath);
            if (!File.Exists(fullIn))
            {
                return 1;
            }

            using var inStream = File.OpenRead(fullIn);
            var decoder = BitmapDecoder.Create(
                inStream,
                BitmapCreateOptions.PreservePixelFormat,
                BitmapCacheOption.OnLoad
            );
            BitmapSource frame = decoder.Frames[0];

            const double maxDim = 1600.0;
            int w = frame.PixelWidth;
            int h = frame.PixelHeight;
            if (Math.Max(w, h) > maxDim)
            {
                double scale = maxDim / Math.Max(w, h);
                var transformed = new TransformedBitmap(frame, new ScaleTransform(scale, scale));
                transformed.Freeze();
                frame = transformed;
            }

            string? parentDir = Path.GetDirectoryName(Path.GetFullPath(outPngPath));
            if (!string.IsNullOrEmpty(parentDir))
            {
                Directory.CreateDirectory(parentDir);
            }

            var encoder = new PngBitmapEncoder();
            encoder.Frames.Add(BitmapFrame.Create(frame));
            using var outStream = File.Create(outPngPath);
            encoder.Save(outStream);
            return 0;
        }
        catch (Exception ex)
        {
            Console.Error.WriteLine(ex.Message);
            return 1;
        }
    }

    private static void ForwardArgsToRunningInstance(string[] args)
    {
        try
        {
            using var client = new NamedPipeClientStream(".", SingleInstancePipeName, PipeDirection.Out);
            client.Connect(1500);
            string json = JsonSerializer.Serialize(args);
            byte[] payload = Encoding.UTF8.GetBytes(json);
            client.Write(payload, 0, payload.Length);
            client.Flush();
        }
        catch
        {
            // Ignore if existing instance is still shutting down
        }
    }
}
