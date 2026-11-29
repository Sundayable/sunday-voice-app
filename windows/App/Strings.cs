using System.Globalization;

namespace SundayVoice;

internal static class Strings
{
    private static readonly bool SystemKorean = CultureInfo.CurrentUICulture.TwoLetterISOLanguageName == "ko";
    private static readonly List<string[]> Rows = Load();
    private static Dictionary<string, string> values = Pick(SystemKorean);

    internal static bool Korean { get; private set; } = SystemKorean;
    internal static string Locale => Korean ? "ko" : "en";

    /// "system", "ko" or "en". Callers rebuild their windows after a change.
    internal static void SetLanguage(string preference)
    {
        bool korean = preference switch { "ko" => true, "en" => false, _ => SystemKorean };
        if (korean == Korean) return;
        Korean = korean;
        values = Pick(korean);
        Theme.ClearFonts();
    }

    internal static string Get(string key) => values.TryGetValue(key, out var value) ? value : key;
    internal static string Format(string key, params object[] args) => string.Format(CultureInfo.CurrentCulture, Get(key), args);

    private static Dictionary<string, string> Pick(bool korean)
    {
        var strings = new Dictionary<string, string>(StringComparer.Ordinal);
        foreach (var columns in Rows) strings[columns[0]] = columns[korean ? 2 : 1];
        return strings;
    }

    private static List<string[]> Load()
    {
        using var stream = typeof(Strings).Assembly.GetManifestResourceStream("SundayVoice.Strings.tsv")!;
        using var reader = new StreamReader(stream);
        var rows = new List<string[]>();
        while (reader.ReadLine() is { } line)
        {
            if (line.Length == 0 || line.StartsWith('#')) continue;
            var columns = line.Split('\t');
            if (columns.Length >= 3) rows.Add(columns);
        }
        return rows;
    }
}
