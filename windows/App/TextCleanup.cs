using System.Text.RegularExpressions;

namespace SundayVoice;

internal static class TextCleanup
{
    private const string Hangul = "[가-힣]";
    private const string Protected = @"https?://[^\s<>]+|[\w.+-]+@[\w.-]+\.[A-Za-z]{2,}|(?<!\w)@[\w.-]+|[-+]?\d+(?:[.,]\d+)*";
    private const string OtherScript = "[\\p{IsCJKUnifiedIdeographs}\\p{IsHiragana}\\p{IsKatakana}\\p{IsCyrillic}\\p{IsArabic}\\p{IsThai}]";

    internal static string Finish(string text)
    {
        string trimmed = Regex.Replace(text.Trim(), @"^(?:(?:um|uh|erm|hmm|음|어)[,，]?\s+)+", "", RegexOptions.IgnoreCase);
        return Regex.Replace(trimmed, @"(?<![가-힣])(열두|열한|다섯|여섯|일곱|여덟|아홉|한|두|세|네|열)시(?=$|[\s,.!?]|에|까지|부터)", "$1 시");
    }

    internal static string StripUnsupported(string text) =>
        Regex.Replace(Regex.Replace(text, OtherScript, ""), @"\s{2,}", " ").Trim();

    internal static bool IsSupported(string text) => Regex.IsMatch(text, "[A-Za-z가-힣]") && !Regex.IsMatch(text, OtherScript);

    internal static string GuardRewrite(string source, string cleaned)
    {
        cleaned = cleaned.Trim();
        if (!IsSupported(cleaned) || cleaned.Length > Math.Max(source.Length + 12, (int)(source.Length * 1.4))
            || Regex.IsMatch(source, Hangul) != Regex.IsMatch(cleaned, Hangul)
            || !Values(source, Protected).SequenceEqual(Values(cleaned, Protected), StringComparer.Ordinal)
            || !Words(source).IsSubsetOf(Words(cleaned)))
        {
            return Finish(source);
        }
        return Finish(cleaned);
    }

    /// Dictate in English: accept an English rewrite only when it keeps URLs, emails, handles and numbers.
    internal static string GuardEnglish(string source, string english)
    {
        english = english.Trim();
        if (!IsSupported(english) || Regex.IsMatch(english, Hangul) || english.Length > source.Length * 3 + 40
            || !Values(source, Protected).ToHashSet(StringComparer.Ordinal).IsSubsetOf(Values(english, Protected)))
            return Finish(source);
        return english;
    }

    private static IEnumerable<string> Values(string text, string pattern) =>
        Regex.Matches(text, pattern).Select(match => match.Value.TrimEnd('.', ',', '!', '?', ')'));

    private static HashSet<string> Words(string text)
    {
        string undotted = Regex.Replace(text, @"\b(?:[A-Za-z]\.){2,}", match => match.Value.Replace(".", ""));
        var words = Values(undotted, "[A-Za-z]+(?:['’-][A-Za-z]+)*")
            .ToHashSet(StringComparer.OrdinalIgnoreCase);
        words.ExceptWith(["um", "uh", "erm", "hmm", "ah"]);
        return words;
    }
}
