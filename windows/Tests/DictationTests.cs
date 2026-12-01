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
    public void StripsStrayOtherScriptCharactersInsteadOfDroppingTheChunk()
    {
        string stripped = TextCleanup.StripUnsupported("마케팅 예산은 今日 조금 늘려야 해요. Figma 파일");
        Assert.Equal("마케팅 예산은 조금 늘려야 해요. Figma 파일", stripped);
        Assert.True(TextCleanup.IsSupported(stripped));
    }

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
    public void DefaultSettingsEnableAnonymousDiagnosticsWithOptOutAndKeepCloudOff()
    {
        var settings = new Settings();
        Assert.True(settings.ShareStats);
        Assert.False(settings.PreferCloud);
        Assert.Equal("stable", settings.NormalizedChannel);
        Assert.Equal(0, settings.MouseButton);
        Assert.NotEqual(Guid.Empty, settings.InstallId);

        Assert.True(settings.ApplyDefaultOnMigrationIfNeeded());
        Assert.False(settings.ApplyDefaultOnMigrationIfNeeded());

        settings.SetShareStatsByUser(false);
        Assert.False(settings.ShareStats);
        Assert.True(settings.DiagnosticsExplicitChoice);
    }

    [Fact]
    public void DiagnosticsCoarseMappingLatencyAndRetentionMatchContract()
    {
        Assert.Equal("local_model_missing", Settings.CoarseErrorCode("local_model_missing"));
        Assert.Equal("http_402", Settings.CoarseErrorCode("402 payment_required"));
        Assert.Equal("http_403", Settings.CoarseErrorCode("403 forbidden"));
        Assert.Equal("http_5xx", Settings.CoarseErrorCode("503 service unavailable"));
        Assert.Equal("model_download_failed", Settings.CoarseErrorCode("model_download_failed"));
        Assert.Equal("mic_denied", Settings.CoarseErrorCode("mic_denied"));
        Assert.Equal("crash", Settings.CoarseErrorCode("crash"));
        Assert.Equal("hang", Settings.CoarseErrorCode("hang"));
        Assert.Equal("unknown", Settings.CoarseErrorCode("private user words never leak"));

        Assert.Equal("lt_500ms", Settings.LatencyBucket(300));
        Assert.Equal("500ms_1s", Settings.LatencyBucket(750));
        Assert.Equal("1s_2s", Settings.LatencyBucket(1500));
        Assert.Equal("2s_5s", Settings.LatencyBucket(3200));
        Assert.Equal("5s_10s", Settings.LatencyBucket(8000));
        Assert.Equal("gt_10s", Settings.LatencyBucket(14000));

        var s = new Settings { FirstSeenDay = "2026-11-20" };
        var day8 = new DateTimeOffset(2026, 11, 28, 12, 0, 0, TimeSpan.Zero);
        Assert.Equal(["d1", "d7"], Settings.DueRetentionPings(s, day8));
        Assert.Empty(Settings.DueRetentionPings(s, day8));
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

    private static byte[] Tone(double seconds, short amplitude = 3000) =>
        Enumerable.Range(0, (int)(seconds * 48_000)).SelectMany(i => BitConverter.GetBytes((short)(i % 48 < 24 ? amplitude : -amplitude))).ToArray();

    private static byte[] Quiet(double seconds) => new byte[(int)(seconds * 48_000) * 2];

    [Fact]
    public void ShortTurnStaysOneChunk()
    {
        var chunker = new LocalStreamingChunker();
        Assert.Empty(chunker.Append(Tone(4)));
        Assert.Empty(chunker.Append(Quiet(0.5)));
        Assert.Equal((int)(4.5 * 48_000) * 2, chunker.Finish()!.Length);
    }

    [Fact]
    public void LongTurnSplitsAtPauseAfterTenSeconds()
    {
        var chunker = new LocalStreamingChunker();
        Assert.Empty(chunker.Append(Tone(6)));
        Assert.Empty(chunker.Append(Quiet(0.4)));   // pause before 10 s does not split
        var chunks = chunker.Append([.. Tone(5), .. Quiet(0.4)]);
        Assert.Single(chunks);
        Assert.InRange(chunks[0].Length / 96_000.0, 11.6, 11.85);
        Assert.Empty(chunker.Append(Tone(2)));
        Assert.InRange(chunker.Finish()!.Length / 96_000.0, 2.05, 2.15);
    }

    [Fact]
    public void ContinuousSpeechSplitsAtTheQuietestPointBeforeTwentyTwoSeconds()
    {
        var chunker = new LocalStreamingChunker();
        byte[] speech = [.. Tone(20.5), .. Tone(0.2, 50), .. Tone(4)];
        var chunks = chunker.Append(speech);
        Assert.Single(chunks);
        Assert.InRange(chunks[0].Length / 96_000.0, 20.5, 20.7);
        Assert.Equal(1, chunker.Committed);
    }

    [Fact]
    public void TinyTailAfterChunksIsDropped()
    {
        var chunker = new LocalStreamingChunker();
        Assert.Single(chunker.Append([.. Tone(10.5), .. Quiet(0.35)]));
        chunker.Append(Quiet(0.02));
        Assert.Null(chunker.Finish());
    }

    [Theory]
    [InlineData(1.0, 50, "hud.processing")]
    [InlineData(2.4, -1, "hud.processing.elapsed")]
    [InlineData(3.0, 40, "hud.processing.progress")]
    [InlineData(3.0, 100, "hud.processing.elapsed")]
    public void ProcessingLabelAppearsAfterTwoSeconds(double elapsed, int percent, string key)
    {
        string label = Overlay.ProcessingLabel(elapsed, percent);
        string expected = key == "hud.processing" ? Strings.Get(key) : key.EndsWith("progress") ? Strings.Format(key, percent) : Strings.Format(key, (int)elapsed);
        Assert.Equal(expected, label);
    }

    [Fact]
    public void PicksTheDiscreteVulkanDeviceOverIntegratedGraphics()
    {
        string[] dandesktop =
        [
            "ggml_vulkan: Found 2 Vulkan devices:\n",
            "ggml_vulkan: 0 = Intel(R) UHD Graphics 770 (Intel Corporation) | uma: 1 | fp16: 1 | bf16: 0 | warp size: 32\n",
            "ggml_vulkan: 1 = NVIDIA GeForce RTX 3060 Ti (NVIDIA) | uma: 0 | fp16: 1 | bf16: 1 | warp size: 32\n",
        ];
        Assert.Equal(1, LocalSpeech.ParseDiscrete(dandesktop));
        Assert.Null(LocalSpeech.ParseDiscrete(["ggml_vulkan: 0 = Intel(R) Iris(R) Xe Graphics | uma: 1 | fp16: 1"]));
        Assert.Null(LocalSpeech.ParseDiscrete([]));
    }

    [Fact]
    public void OriginalAsSpokenNeverPinsToUiLanguageAndKeepsMixedPromptKoreanOnly()
    {
        Assert.Equal("auto", LocalSpeech.ResolveActionLanguage(VoiceAction.Dictate));
        Assert.Equal("en", LocalSpeech.ResolveActionLanguage(VoiceAction.English));
        Assert.Equal(["ko", "en"], LocalSpeech.AllowedLanguages);
        Assert.Equal("ko", LocalSpeech.ChooseDetectedLanguage("ko"));
        Assert.Equal("en", LocalSpeech.ChooseDetectedLanguage("en"));
        Assert.Equal("en", LocalSpeech.ChooseDetectedLanguage("EN"));
        Assert.Equal("ko", LocalSpeech.ChooseDetectedLanguage("ja"));
        Assert.Equal("ko", LocalSpeech.ChooseDetectedLanguage(null));
        Assert.True(LocalSpeech.ShouldUseMixedPrompt(LocalModel.Turbo, "ko"));
        Assert.False(LocalSpeech.ShouldUseMixedPrompt(LocalModel.Turbo, "en"));
        Assert.False(LocalSpeech.ShouldUseMixedPrompt(LocalModel.Base, "ko"));
    }
}
