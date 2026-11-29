using System.Buffers.Binary;
using Xunit;

namespace SundayVoice.Tests;

public sealed class DictationTests
{
    [Fact]
    public void ResamplesCaptureToEachServiceRate()
    {
        short[] values = [300, 900, -300, -900, 600, 300];
        byte[] capture = new byte[values.Length * sizeof(short)];
        for (int index = 0; index < values.Length; index++)
            BinaryPrimitives.WriteInt16LittleEndian(capture.AsSpan(index * sizeof(short)), values[index]);

        byte[] cloud = Audio.CloudPcm(capture);
        Assert.Equal(6, cloud.Length);
        Assert.Equal((short)600, BinaryPrimitives.ReadInt16LittleEndian(cloud));
        Assert.Equal((short)-600, BinaryPrimitives.ReadInt16LittleEndian(cloud.AsSpan(2)));
        Assert.Equal((short)450, BinaryPrimitives.ReadInt16LittleEndian(cloud.AsSpan(4)));
        Assert.Equal([300f / 32768f, 0f], Audio.WhisperSamples(capture));
        Assert.Equal(30 * 48_000, Audio.CloudPcm(new byte[Audio.MaxBytes]).Length);
        Assert.Equal(30 * 16_000, Audio.WhisperSamples(new byte[Audio.MaxBytes]).Length);
    }

    [Theory]
    [InlineData("내일 Google Meet에서 3시에 봐요", "내일 Google Meet에서 3시에 봐요.", true)]
    [InlineData("내일 Google Meet에서 3시에 봐요", "See you at Google Meet tomorrow at 3.", false)]
    [InlineData("내일 Google Meet에서 3시에 봐요", "내일 Google Meet에서 8시에 봐요.", false)]
    [InlineData("Check https://example.com/a", "Check https://example.com/b.", false)]
    [InlineData("Ask @sunday for the link", "Ask @monday for the link.", false)]
    public void RewritePreservesProtectedDetails(string source, string edited, bool accept) =>
        Assert.Equal(accept ? edited : source, TextCleanup.GuardRewrite(source, edited));

    [Theory]
    [InlineData("내일 Google Meet", true)]
    [InlineData("English", true)]
    [InlineData("한국어", true)]
    [InlineData("今日は", false)]
    [InlineData("Bonjour Привет", false)]
    [InlineData("", false)]
    public void RejectsUnsupportedScripts(string text, bool expected) => Assert.Equal(expected, TextCleanup.IsSupported(text));

    [Fact]
    public async Task StreamsOnlyCompleteRewrite()
    {
        const string delta = "data: {\"choices\":[{\"delta\":{\"content\":\"한국어 and English\"},\"finish_reason\":null}]}\n\n";
        const string stop = "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n";
        Assert.Equal("한국어 and English", await Cloud.ReadRewriteAsync(new StringReader(delta + stop), default));
        Assert.Null(await Cloud.ReadRewriteAsync(new StringReader(delta + "data: [DONE]\n"), default));
        Assert.Null(await Cloud.ReadRewriteAsync(new StringReader(delta + stop.Replace("stop", "length")), default));
    }

    [Fact]
    public void DefaultSettingsKeepNetworkOptInsOff()
    {
        var settings = new Settings();
        Assert.False(settings.ShareStats);
        Assert.False(settings.PreferCloud);
        Assert.Equal(0, settings.MouseButton);
        Assert.NotEqual(Guid.Empty, settings.InstallId);
    }

    [Fact]
    public void ShortcutsRoundTripAndMigrateTheMouseButton()
    {
        foreach (var shortcut in new[] { Shortcut.DefaultDictate, Shortcut.DefaultEnglish, new Shortcut(Mods.Ctrl | Mods.Shift, 0x78, 0), new Shortcut(Mods.None, 0, Shortcut.MouseBack) })
            Assert.Equal(shortcut, Shortcut.Parse(shortcut.ToString()));
        Assert.Null(Shortcut.Parse("0:0:0"));
        Assert.Null(Shortcut.Parse("garbage"));

        var settings = new Settings { MouseButton = 1 };
        Assert.Equal(Shortcut.DefaultDictate, settings.Get(VoiceAction.Dictate, false));
        Assert.Equal(new Shortcut(Mods.None, 0, Shortcut.MouseBack), settings.Get(VoiceAction.Dictate, true));
        settings.Set(VoiceAction.Dictate, false, null);
        Assert.Null(settings.Get(VoiceAction.Dictate, false));
        settings.RestoreDefaultShortcuts();
        Assert.Equal(Shortcut.DefaultDictate, settings.Get(VoiceAction.Dictate, false));
        Assert.Null(settings.Get(VoiceAction.Dictate, true));
        Assert.Equal(2, settings.Bindings().Count());
    }

    [Theory]
    [InlineData(0, 0x41, 0, "keys.typingKey")]   // A
    [InlineData(4, 0x41, 0, "keys.typingKey")]   // Shift+A
    [InlineData(4, 0, 0, "keys.typingKey")]      // Shift alone
    [InlineData(8, 0, 0, "keys.typingKey")]      // Win alone
    [InlineData(8, 0x44, 0, "keys.takenByApp")]  // Win+D
    [InlineData(2, 0x09, 0, "keys.takenByApp")]  // Alt+Tab
    [InlineData(1, 0x43, 0, "keys.takenByApp")]  // Ctrl+C
    [InlineData(9, 0, 0, null)]                  // Ctrl+Win
    [InlineData(16, 0, 0, null)]                 // Right Ctrl
    [InlineData(0, 0x7B, 0, null)]               // F12
    [InlineData(0, 0, 2, null)]                  // Mouse forward
    public void FlagsShortcutsThatBreakTyping(int mods, int key, int mouse, string? problem) =>
        Assert.Equal(problem, new Shortcut((Mods)mods, key, mouse).Problem());

    [Theory]
    [InlineData("내일 3시에 Google Meet 링크 보내 주세요", "Please send the Google Meet link at 3 tomorrow.", true)]
    [InlineData("내일 3시에 Google Meet 링크 보내 주세요", "Please send the Google Meet link at 4 tomorrow.", false)]
    [InlineData("내일 3시에 Google Meet 링크 보내 주세요", "내일 3시에 링크 보내 주세요.", false)]
    public void EnglishRewriteKeepsProtectedDetails(string source, string english, bool accept) =>
        Assert.Equal(accept ? english : TextCleanup.Finish(source), TextCleanup.GuardEnglish(source, english));

    [Fact]
    public void EveryStringHasEnglishAndKorean()
    {
        using var stream = typeof(Settings).Assembly.GetManifestResourceStream("SundayVoice.Strings.tsv")!;
        using var reader = new StreamReader(stream);
        while (reader.ReadLine() is { } line)
        {
            var columns = line.Split('\t');
            Assert.Equal(3, columns.Length);
            Assert.All(columns, column => Assert.False(string.IsNullOrWhiteSpace(column)));
        }
    }
}
