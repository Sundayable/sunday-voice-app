using System.Globalization;

namespace SundayVoice;

internal static class Strings
{
    internal static readonly bool Korean = CultureInfo.CurrentUICulture.TwoLetterISOLanguageName == "ko";
    internal static readonly string Locale = Korean ? "ko" : "en";
    private static readonly IReadOnlyDictionary<string, string> Values = Load();

    internal static string Get(string key) => Values[key];
    internal static string Format(string key, object value) => string.Format(CultureInfo.CurrentCulture, Get(key), value);

    private static Dictionary<string, string> Load()
    {
        using var stream = typeof(Strings).Assembly.GetManifestResourceStream("SundayVoice.Strings.tsv")!;
        using var reader = new StreamReader(stream);
        var strings = new Dictionary<string, string>(StringComparer.Ordinal);
        while (reader.ReadLine() is { } line)
        {
            var columns = line.Split('\t');
            strings.Add(columns[0], columns[Korean ? 2 : 1]);
        }
        return strings;
    }
}
