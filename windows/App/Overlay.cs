using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Drawing.Text;
using System.Runtime.InteropServices;
using static SundayVoice.Strings;

namespace SundayVoice;

internal enum PillState { Hidden, Preparing, Listening, Processing, Done, Copied, Pending, Error }

/// The recording pill: a 32 px rounded capsule with a level meter, like the Mac HUD.
/// Click-through, never activates, sits above the taskbar on the screen with the pointer.
internal sealed class Overlay : Form
{
    private const int Inset = 16;
    private readonly System.Windows.Forms.Timer frame = new() { Interval = 42 };
    private readonly System.Windows.Forms.Timer hide = new();
    private readonly float[] levels = new float[14];
    private float incoming;
    private PillState state;
    private string text = "";
    private string? tag;
    private int tick;
    private DateTime processingStarted;
    private volatile int progress = -1;

    /// Processing pills stay minimal under 2 s, then show elapsed seconds or decode progress (Mac 0.3.40).
    internal const double ProgressRevealSeconds = 2.0;

    internal Overlay()
    {
        FormBorderStyle = FormBorderStyle.None;
        ShowInTaskbar = false;
        StartPosition = FormStartPosition.Manual;
        TopMost = true;
        frame.Tick += (_, _) => { tick++; Push(); Render(); };
        hide.Tick += (_, _) => { hide.Stop(); Show(PillState.Hidden); };
    }

    protected override CreateParams CreateParams
    {
        get
        {
            var cp = base.CreateParams;
            cp.ExStyle |= 0x80000 | 0x20 | 0x80 | 0x8 | 0x08000000; // layered, transparent, toolwindow, topmost, noactivate
            return cp;
        }
    }

    protected override bool ShowWithoutActivation => true;

    /// Thread-safe level input from the capture thread.
    internal void SetLevel(float level) => incoming = Math.Max(incoming * 0.6f, level);

    /// Thread-safe decode progress (0-100) from the local engine.
    internal void SetProgress(int percent) => progress = percent;

    internal static string ProcessingLabel(double elapsedSeconds, int percent)
    {
        if (elapsedSeconds < ProgressRevealSeconds) return Get("hud.processing");
        if (percent is > 0 and < 100) return Format("hud.processing.progress", percent);
        return Format("hud.processing.elapsed", (int)elapsedSeconds);
    }

    internal void Show(PillState next, string? message = null, VoiceAction action = VoiceAction.Dictate)
    {
        state = next;
        hide.Stop();
        tag = next is PillState.Listening or PillState.Processing or PillState.Preparing
            ? Get(action == VoiceAction.English ? "hud.mode.english" : "hud.mode.bilingual") : null;
        text = message ?? next switch
        {
            PillState.Preparing => Get("hud.preparing"),
            PillState.Listening => Get("hud.speak"),
            PillState.Processing => Get("hud.processing"),
            PillState.Done => Get("hud.done"),
            PillState.Copied => Get("hud.copied"),
            PillState.Pending => Get("hud.pending"),
            _ => ""
        };
        if (next == PillState.Hidden)
        {
            frame.Stop();
            if (IsHandleCreated) Native.HideWindow(Handle);
            return;
        }
        if (next == PillState.Listening) Array.Clear(levels);
        if (next == PillState.Processing) { processingStarted = DateTime.UtcNow; progress = -1; }
        int after = next switch { PillState.Done => 600, PillState.Copied => 1200, PillState.Pending => 4000, PillState.Error => 5000, _ => 0 };
        if (after > 0) { hide.Interval = after; hide.Start(); }
        if (!IsHandleCreated) CreateHandle();
        Native.ShowNoActivate(Handle);
        if (next is PillState.Listening or PillState.Processing or PillState.Preparing) frame.Start(); else frame.Stop();
        Render();
    }

    private void Push()
    {
        Array.Copy(levels, 1, levels, 0, levels.Length - 1);
        levels[^1] = incoming;
        incoming *= 0.5f;
    }

    private void Render()
    {
        if (state == PillState.Hidden || !IsHandleCreated) return;
        if (state == PillState.Processing) text = ProcessingLabel((DateTime.UtcNow - processingStarted).TotalSeconds, progress);
        bool dark = Theme.Dark;
        Color fill = dark ? Theme.InkColor : Theme.Alpha(Theme.CardColor, 0.97);
        Color ink = dark ? Theme.PaperColor : Theme.InkColor;
        Color muted = dark ? Theme.DustColor : Theme.TextMutedColor;
        float scale = DeviceDpi / 96f;
        using var font = new Font(Korean ? "Malgun Gothic" : "Segoe UI", 10f * scale, Korean ? FontStyle.Bold : FontStyle.Regular, GraphicsUnit.Pixel);
        using var brandFont = Korean ? null : Theme.Body(10f, true) is { } f ? new Font(f.FontFamily, 13f * scale, FontStyle.Regular, GraphicsUnit.Pixel) : null;
        var textFont = brandFont ?? new Font(font.FontFamily, 13f * scale, font.Style, GraphicsUnit.Pixel);
        using var tagFont = new Font(textFont.FontFamily, 11f * scale, textFont.Style, GraphicsUnit.Pixel);
        using var measure = new Bitmap(1, 1);
        using var mg = Graphics.FromImage(measure);
        float textWidth = mg.MeasureString(text, textFont, PointF.Empty, StringFormat.GenericTypographic).Width;
        float tagWidth = tag is null ? 0 : mg.MeasureString(tag, tagFont, PointF.Empty, StringFormat.GenericTypographic).Width + 12 * scale;
        float icon = state is PillState.Listening ? 20 * scale : state is PillState.Processing ? 24 * scale : 14 * scale;
        float height = 32 * scale, gap = 9 * scale;
        float width = 11 * scale + icon + gap + textWidth + (tag is null ? 0 : gap + tagWidth) + 12 * scale;
        int margin = (int)(Inset * scale);
        int w = (int)Math.Ceiling(width) + margin * 2, h = (int)Math.Ceiling(height) + margin * 2;

        using var bitmap = new Bitmap(w, h, PixelFormat.Format32bppPArgb);
        using (var g = Graphics.FromImage(bitmap))
        {
            Theme.Smooth(g);
            g.TextRenderingHint = TextRenderingHint.AntiAliasGridFit;
            var pill = new RectangleF(margin, margin, width, height);
            for (int i = 6; i >= 1; i--)
            {
                using var soft = Theme.Round(new RectangleF(pill.X - i, pill.Y - i + 4 * scale, pill.Width + i * 2, pill.Height + i * 2), 12 * scale + i);
                using var shadow = new SolidBrush(Color.FromArgb(dark ? 18 : 7, 0, 0, 0));
                g.FillPath(shadow, soft);
            }
            using (var path = Theme.Round(pill, 12 * scale))
            {
                using var brush = new SolidBrush(fill);
                g.FillPath(brush, path);
                using var hairline = new Pen(dark ? Theme.Alpha(Theme.PaperColor, 0.12) : Theme.Alpha(Theme.InkColor, 0.10));
                g.DrawPath(hairline, path);
            }
            float x = pill.X + 11 * scale, mid = pill.Y + height / 2;
            using var inkBrush = new SolidBrush(ink);
            switch (state)
            {
                case PillState.Listening:
                {
                    float[] weights = [0.55f, 0.85f, 1f, 0.8f, 0.6f];
                    float level = levels.Max();
                    for (int i = 0; i < 5; i++)
                    {
                        float jitter = levels[(levels.Length - 1 - i * 2 + levels.Length) % levels.Length];
                        float bar = Math.Clamp(3 + 11 * Math.Max(level * weights[i], jitter * 0.8f), 3, 14) * scale;
                        using var cap = Theme.Round(new RectangleF(x + i * 4.5f * scale, mid - bar / 2, 2.5f * scale, bar), 1.25f * scale);
                        g.FillPath(inkBrush, cap);
                    }
                    break;
                }
                case PillState.Processing:
                    for (int i = 0; i < 3; i++)
                    {
                        double phase = (tick * 42 / 1200.0 * Math.PI * 2) - i * 0.9;
                        int alpha = (int)(90 + 165 * (0.5 + 0.5 * Math.Sin(phase)));
                        using var dot = new SolidBrush(Color.FromArgb(alpha, ink));
                        g.FillEllipse(dot, x + i * 8 * scale, mid - 2.5f * scale, 5 * scale, 5 * scale);
                    }
                    break;
                case PillState.Preparing:
                {
                    using var pen = new Pen(muted, 1.6f * scale);
                    g.DrawArc(pen, x, mid - 6.5f * scale, 13 * scale, 13 * scale, tick * 17 % 360, 270);
                    break;
                }
                case PillState.Done:
                case PillState.Copied:
                {
                    using var pen = new Pen(Theme.Approval, 2f * scale) { StartCap = LineCap.Round, EndCap = LineCap.Round, LineJoin = LineJoin.Round };
                    g.DrawLines(pen, [new PointF(x + 1 * scale, mid), new PointF(x + 5 * scale, mid + 4 * scale), new PointF(x + 13 * scale, mid - 4.5f * scale)]);
                    break;
                }
                default:
                {
                    using var pen = new Pen(ink, 1.5f * scale);
                    g.DrawEllipse(pen, x, mid - 7 * scale, 14 * scale, 14 * scale);
                    g.FillRectangle(inkBrush, x + 6.25f * scale, mid - 4 * scale, 1.5f * scale, 5 * scale);
                    g.FillRectangle(inkBrush, x + 6.25f * scale, mid + 2.5f * scale, 1.5f * scale, 1.5f * scale);
                    break;
                }
            }
            x += icon + gap;
            using var textBrush = new SolidBrush(state is PillState.Preparing ? muted : ink);
            float textHeight = g.MeasureString(text, textFont, PointF.Empty, StringFormat.GenericTypographic).Height;
            g.DrawString(text, textFont, textBrush, x, mid - textHeight / 2, StringFormat.GenericTypographic);
            if (tag is not null)
            {
                x += textWidth + gap;
                var r = new RectangleF(x, mid - 9 * scale, tagWidth, 18 * scale);
                using var tagPath = Theme.Round(r, 5 * scale);
                using var tagFill = new SolidBrush(Theme.Alpha(ink, dark ? 0.10 : 0.06));
                g.FillPath(tagFill, tagPath);
                using var mutedBrush = new SolidBrush(muted);
                float tagHeight = g.MeasureString(tag, tagFont, PointF.Empty, StringFormat.GenericTypographic).Height;
                g.DrawString(tag, tagFont, mutedBrush, x + 6 * scale, mid - tagHeight / 2, StringFormat.GenericTypographic);
            }
        }
        if (brandFont is null) textFont.Dispose();

        var screen = Screen.FromPoint(Cursor.Position).WorkingArea;
        var location = new Point(screen.Left + (screen.Width - w) / 2, screen.Bottom - h - (int)(12 * scale));
        Native.UpdateLayered(Handle, bitmap, location);
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing) { frame.Dispose(); hide.Dispose(); }
        base.Dispose(disposing);
    }
}

internal static partial class Native
{
    [StructLayout(LayoutKind.Sequential)] private struct BlendFunction { internal byte Op, Flags, Alpha, Format; }
    [DllImport("user32")] private static extern bool UpdateLayeredWindow(nint window, nint dst, ref Point position, ref Size size, nint src,
        ref Point srcPosition, int key, ref BlendFunction blend, int flags);
    [DllImport("user32")] private static extern nint GetDC(nint window);
    [DllImport("user32")] private static extern int ReleaseDC(nint window, nint dc);
    [DllImport("gdi32")] private static extern nint CreateCompatibleDC(nint dc);
    [DllImport("gdi32")] private static extern bool DeleteDC(nint dc);
    [DllImport("gdi32")] private static extern nint SelectObject(nint dc, nint obj);
    [DllImport("gdi32")] private static extern bool DeleteObject(nint obj);
    [DllImport("user32")] private static extern bool ShowWindow(nint window, int command);

    internal static void ShowNoActivate(nint window) => ShowWindow(window, 4);
    internal static void HideWindow(nint window) => ShowWindow(window, 0);

    internal static void UpdateLayered(nint window, Bitmap bitmap, Point location)
    {
        nint screen = GetDC(0), memory = CreateCompatibleDC(screen), hbitmap = bitmap.GetHbitmap(Color.FromArgb(0)), old = SelectObject(memory, hbitmap);
        try
        {
            var size = bitmap.Size;
            var source = Point.Empty;
            var blend = new BlendFunction { Op = 0, Flags = 0, Alpha = 255, Format = 1 };
            UpdateLayeredWindow(window, screen, ref location, ref size, memory, ref source, 0, ref blend, 2);
        }
        finally
        {
            SelectObject(memory, old);
            DeleteObject(hbitmap);
            DeleteDC(memory);
            ReleaseDC(0, screen);
        }
    }
}
