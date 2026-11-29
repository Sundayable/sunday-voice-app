using System.Drawing.Drawing2D;
using System.Drawing.Text;
using System.Runtime.InteropServices;
using Microsoft.Win32;

namespace SundayVoice;

/// Sundayable Brand 2.0 palette and type, matching the Mac app's Theme.swift.
/// Light = Paper ground, Card panels, Ink type. Dark = Night ground, Ink panels, Paper type.
internal static class Theme
{
    internal static readonly Color PaperColor = Hex(0xF5F3EE), CardColor = Hex(0xFCFBF8), InkColor = Hex(0x1B2233),
        NightColor = Hex(0x0A0F1E), SlateColor = Hex(0x6A7389), DustColor = Hex(0xCCBFBC), LineColor = Hex(0xDDD9D0),
        SurfaceColor = Hex(0xECE9E2), Approval = Hex(0x3E7C4F), TextMutedColor = Hex(0x4F5768), Warning = Hex(0xB86E1E);

    internal static bool Dark { get; private set; } = ReadDark();
    internal static Color Ground => Dark ? NightColor : PaperColor;
    internal static Color Panel => Dark ? InkColor : CardColor;
    internal static Color Text => Dark ? PaperColor : InkColor;
    internal static Color Muted => Dark ? DustColor : TextMutedColor;
    internal static Color Rule => Dark ? Blend(PaperColor, NightColor, 0.18) : LineColor;
    internal static Color Well => Dark ? Blend(NightColor, InkColor, 0.6) : PaperColor;
    internal static Color Structure => Dark ? PaperColor : InkColor;
    internal static Color OnStructure => Dark ? NightColor : PaperColor;
    internal static Color Rail => Dark ? Blend(InkColor, NightColor, 0.55) : Blend(SurfaceColor, PaperColor, 0.6);

    private static readonly PrivateFontCollection Collection = new();
    private static readonly Dictionary<string, Font> Cache = [];

    internal static void Refresh() => Dark = ReadDark();

    private static bool ReadDark()
    {
        try { return Registry.GetValue(@"HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize", "AppsUseLightTheme", 1) is 0; }
        catch (Exception error) when (error is System.Security.SecurityException or IOException) { return false; }
    }

    /// Fonts ship with the app (SIL OFL) and are registered for this process only.
    internal static void RegisterFonts()
    {
        string folder = Path.Combine(AppContext.BaseDirectory, "Fonts");
        if (!Directory.Exists(folder)) return;
        foreach (string file in Directory.GetFiles(folder, "*.ttf"))
        {
            try
            {
                Collection.AddFontFile(file);
                AddFontResourceEx(file, 0x10, 0);
            }
            catch (Exception error) when (error is FileNotFoundException or ExternalException or ArgumentException) { }
        }
    }

    // Hangul is not in the brand fonts; Korean UI uses Malgun Gothic, the Windows counterpart of the Mac's system fallback.
    private static string Family(string brand) => Strings.Korean ? "Malgun Gothic" : brand;

    internal static Font Display(float size, bool semibold = false) =>
        Get(semibold ? "Gabarito SemiBold" : "Gabarito", size, Strings.Korean || !semibold ? FontStyle.Bold : FontStyle.Regular);
    internal static Font Body(float size = 10.5f, bool medium = false) => Get(medium ? "Figtree Medium" : "Figtree", size,
        medium && Strings.Korean ? FontStyle.Bold : FontStyle.Regular);
    internal static Font Label(float size = 8f) => Get("IBM Plex Mono Medium", size, FontStyle.Regular, mono: true);

    private static Font Get(string brand, float size, FontStyle style, bool mono = false)
    {
        string family = mono && Strings.Korean ? "Malgun Gothic" : mono ? brand : Family(brand);
        string key = $"{family}|{size}|{style}";
        if (Cache.TryGetValue(key, out var cached)) return cached;
        FontFamily? match = Collection.Families.FirstOrDefault(f => f.Name.Equals(family, StringComparison.OrdinalIgnoreCase));
        Font font;
        try
        {
            font = match is not null ? new Font(match, size, style, GraphicsUnit.Point) : new Font(family, size, style, GraphicsUnit.Point);
            if (match is null && !font.Name.Equals(family, StringComparison.OrdinalIgnoreCase))
            {
                font.Dispose();
                font = new Font("Segoe UI", size, style, GraphicsUnit.Point);
            }
        }
        catch (ArgumentException) { font = new Font("Segoe UI", size, style, GraphicsUnit.Point); }
        Cache[key] = font;
        return font;
    }

    internal static void ClearFonts()
    {
        foreach (var font in Cache.Values) font.Dispose();
        Cache.Clear();
    }

    /// Windows 11 chrome: Mica title bar, rounded corners and a dark title bar in dark mode.
    internal static void ApplyWindowChrome(Form form)
    {
        if (!OperatingSystem.IsWindowsVersionAtLeast(10, 0, 22000)) return;
        int dark = Dark ? 1 : 0, round = 2, mica = 2;
        DwmSetWindowAttribute(form.Handle, 20, ref dark, sizeof(int));
        DwmSetWindowAttribute(form.Handle, 33, ref round, sizeof(int));
        DwmSetWindowAttribute(form.Handle, 38, ref mica, sizeof(int));
    }

    internal static GraphicsPath Round(RectangleF r, float radius)
    {
        var path = new GraphicsPath();
        float d = Math.Min(radius * 2, Math.Min(r.Width, r.Height));
        if (d <= 0) { path.AddRectangle(r); return path; }
        path.AddArc(r.X, r.Y, d, d, 180, 90);
        path.AddArc(r.Right - d, r.Y, d, d, 270, 90);
        path.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90);
        path.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
        path.CloseFigure();
        return path;
    }

    internal static void Smooth(Graphics g)
    {
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.PixelOffsetMode = PixelOffsetMode.HighQuality;
    }

    internal static Color Hex(uint value, int alpha = 255) =>
        Color.FromArgb(alpha, (int)(value >> 16) & 0xFF, (int)(value >> 8) & 0xFF, (int)value & 0xFF);

    internal static Color Alpha(Color color, double opacity) => Color.FromArgb((int)Math.Round(255 * opacity), color);

    internal static Color Blend(Color top, Color bottom, double opacity) => Color.FromArgb(
        (int)(top.R * opacity + bottom.R * (1 - opacity)),
        (int)(top.G * opacity + bottom.G * (1 - opacity)),
        (int)(top.B * opacity + bottom.B * (1 - opacity)));

    [DllImport("gdi32", CharSet = CharSet.Unicode)] private static extern int AddFontResourceEx(string name, uint flags, nint reserved);
    [DllImport("dwmapi")] private static extern int DwmSetWindowAttribute(nint window, int attribute, ref int value, int size);
}
