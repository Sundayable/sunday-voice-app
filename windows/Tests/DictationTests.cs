using System.Buffers.Binary;
using System.Formats.Tar;
using System.IO.Compression;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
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

    [Fact]
    public void EarlyLanguagePrefixSkipsLeadingSilenceAndFiresOnce()
    {
        var chunker = new LocalStreamingChunker();
        chunker.Append(Quiet(1.0));
        Assert.Null(chunker.TryTakeLanguagePrefix());

        chunker.Append(Tone(1.0));
        Assert.Null(chunker.TryTakeLanguagePrefix());

        chunker.Append(Tone(0.6));
        byte[]? prefix = chunker.TryTakeLanguagePrefix();
        Assert.NotNull(prefix);
        // Leading 1.0 s silence is trimmed; only active speech from the first loud frame onward is returned.
        Assert.InRange(prefix.Length / 96_000.0, 1.55, 1.65);

        // One-shot per recording session.
        chunker.Append(Tone(2.0));
        Assert.Null(chunker.TryTakeLanguagePrefix());
    }

    [Fact]
    public async Task LocalStreamingSessionReusesEarlyDetectedLanguageAcrossChunksAndTail()
    {
        var stub = new StubLocalTranscriber(detect: (_, _) => Task.FromResult<string?>("ko"));
        var session = new LocalStreamingSession(stub, "auto", CancellationToken.None);

        // First 2 s of active speech triggers early background detection.
        byte[] head = [.. Quiet(0.4), .. Tone(2.0)];
        session.Append(head, head.Length);

        // Continue speaking past 10 s pause so both a committed chunk and a final tail are transcribed.
        byte[] mid = [.. Tone(9.0), .. Quiet(0.35)];
        session.Append(mid, mid.Length);
        byte[] tail = Tone(1.5);
        session.Append(tail, tail.Length);

        string? result = await session.FinishAsync(null);
        Assert.False(session.Failed);
        Assert.Equal("ok ok", result);
        Assert.Equal(1, stub.DetectCalls);
        Assert.Equal(["ko", "ko"], stub.TranscribeLanguages);
    }

    [Fact]
    public async Task LocalStreamingSessionFallsBackToAutoWhenEarlyDetectionFailsOrTurnIsShort()
    {
        var failing = new StubLocalTranscriber(detect: (_, _) => throw new InvalidOperationException("transient"));
        var session1 = new LocalStreamingSession(failing, "auto", CancellationToken.None);
        byte[] twoSec = Tone(2.0);
        session1.Append(twoSec, twoSec.Length);
        Assert.Equal("ok", await session1.FinishAsync(null));
        Assert.False(session1.Failed);
        Assert.Equal(["auto"], failing.TranscribeLanguages);

        var shortStub = new StubLocalTranscriber(detect: (_, _) => Task.FromResult<string?>("en"));
        var session2 = new LocalStreamingSession(shortStub, "auto", CancellationToken.None);
        byte[] oneSec = Tone(1.0);
        session2.Append(oneSec, oneSec.Length);
        Assert.Equal("ok", await session2.FinishAsync(null));
        Assert.Equal(0, shortStub.DetectCalls);
        Assert.Equal(["auto"], shortStub.TranscribeLanguages);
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

        Assert.True(LocalSpeech.ShouldReloadForDiscreteGpu(found: 1, flashAttention: false));
        Assert.True(LocalSpeech.ShouldReloadForDiscreteGpu(found: 1, flashAttention: true));
        Assert.True(LocalSpeech.ShouldReloadForDiscreteGpu(found: 0, flashAttention: true));
        Assert.False(LocalSpeech.ShouldReloadForDiscreteGpu(found: 0, flashAttention: false));
        Assert.False(LocalSpeech.ShouldReloadForDiscreteGpu(found: null, flashAttention: true));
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

    [Fact]
    public void TargetMatchesAllowsZeroFocusAndSameWindowFocusShiftWhileGuardingPasswords()
    {
        var chromiumStart = new Native.Target(Window: 100, Focus: 0, Thread: 1);
        var chromiumNow = new Native.Target(Window: 100, Focus: 0, Thread: 1);
        Assert.True(Paste.TargetMatches(chromiumStart, chromiumNow, _ => false));

        var imeStart = new Native.Target(Window: 200, Focus: 201, Thread: 2);
        var imeShifted = new Native.Target(Window: 200, Focus: 202, Thread: 2);
        Assert.True(Paste.TargetMatches(imeStart, imeShifted, _ => false));

        var switchedApp = new Native.Target(Window: 300, Focus: 301, Thread: 3);
        Assert.False(Paste.TargetMatches(imeStart, switchedApp, _ => false));
        Assert.False(Paste.TargetMatches(default, chromiumNow, _ => false));

        Assert.False(Paste.TargetMatches(imeStart, imeShifted, t => t.Focus == 201));
        Assert.False(Paste.TargetMatches(imeStart, imeShifted, t => t.Focus == 202));
    }

    [Fact]
    public void HangWatchdogSuppressesSleepAndDetectsGenuineUiStall()
    {
        var tracker = new HangWatchdogTracker(0.0);

        // Normal responsive ticks
        Assert.False(tracker.ShouldReportHang(5.0));
        tracker.RecordPong(5.1);
        Assert.False(tracker.ShouldReportHang(10.0));
        tracker.RecordPong(10.1);

        // Explicit sleep + resume across 120s must not report hang
        tracker.OnSuspend(12.0);
        Assert.False(tracker.ShouldReportHang(132.0));
        tracker.OnResume(132.0);
        Assert.False(tracker.ShouldReportHang(137.0));
        tracker.RecordPong(137.1);

        // Modern Standby S0ix timer gap (>15s without explicit Suspend) must not report hang
        Assert.False(tracker.ShouldReportHang(200.0));
        Assert.False(tracker.ShouldReportHang(205.0));

        // Genuine UI stall (no pong since 200.0, normal 5s ticks at 205 and 210 -> elapsed 10s > 9s)
        Assert.True(tracker.ShouldReportHang(210.0));
        // Deduplicated to at most once per session
        Assert.False(tracker.ShouldReportHang(215.0));
    }

    [Fact]
    public void ShortcutHooksKeepArrivingModifierWhenGetAsyncKeyStateLagsInLowLevelHook()
    {
        var osDown = new HashSet<int>();
        var events = new List<string>();
        int menuSuppressed = 0;

        using var hooks = new ShortcutHooks(
            key => osDown.Contains((int)key),
            () => menuSuppressed++,
            () => new Native.Target(10, 20, 30),
            installHooks: false)
        {
            Bindings =
            [
                (VoiceAction.Dictate, Shortcut.DefaultDictate),
                (VoiceAction.English, Shortcut.DefaultEnglish),
            ]
        };
        hooks.Pressed += (action, _) => events.Add($"press:{action}");
        hooks.Released += action => events.Add($"release:{action}");

        // Simulate real WH_KEYBOARD_LL timing: GetAsyncKeyState updates ONLY AFTER the hook returns.
        // 1) Press Left Ctrl (0xA2)
        Assert.False(hooks.HandleKey(0xA2, down: true, up: false));
        osDown.Add(0xA2);
        Assert.False(hooks.IsArmed);

        // 2) Press Left Win (0x5B) -> Ctrl is down in OS state, Win is not yet down in OS state.
        Assert.False(hooks.HandleKey(0x5B, down: true, up: false));
        osDown.Add(0x5B);
        Assert.True(hooks.IsArmed);

        // 3) 180ms hold timer fires -> starts dictation
        hooks.FireHoldForTest();
        Assert.Equal(["press:Dictate"], events);
        Assert.Equal(1, menuSuppressed);

        // 4) Release Left Win (0x5B) while OS state still lags as down -> stops immediately without re-adding
        Assert.False(hooks.HandleKey(0x5B, down: false, up: true));
        osDown.Remove(0x5B);
        Assert.Equal(["press:Dictate", "release:Dictate"], events);

        // 5) Release Left Ctrl (0xA2) while OS state still lags as down -> stays disarmed
        Assert.False(hooks.HandleKey(0xA2, down: false, up: true));
        osDown.Remove(0xA2);
        Assert.False(hooks.IsArmed);
    }

    [Fact]
    public void ShortcutHooksSupportSingleModifierHoldAndModifierPlusKeyCombosUnderHookLag()
    {
        var osDown = new HashSet<int>();
        var events = new List<string>();

        using var hooks = new ShortcutHooks(
            key => osDown.Contains((int)key),
            () => { },
            () => new Native.Target(10, 20, 30),
            installHooks: false)
        {
            Bindings =
            [
                (VoiceAction.Dictate, new Shortcut(Mods.RightCtrl, 0, 0)),
                (VoiceAction.English, new Shortcut(Mods.Alt, 0x51, 0)), // Alt + Q
            ]
        };
        hooks.Pressed += (action, _) => events.Add($"press:{action}");
        hooks.Released += action => events.Add($"release:{action}");

        // Single modifier hold (Right Ctrl = 0xA3) must arm immediately on first keydown, before key repeat.
        Assert.False(hooks.HandleKey(0xA3, down: true, up: false));
        osDown.Add(0xA3);
        Assert.True(hooks.IsArmed);
        hooks.FireHoldForTest();
        Assert.Equal(["press:Dictate"], events);
        Assert.False(hooks.HandleKey(0xA3, down: false, up: true));
        osDown.Remove(0xA3);
        Assert.Equal(["press:Dictate", "release:Dictate"], events);

        // Modifier + key combo (Alt + Q): Left Alt (0xA4) must survive Arm/Prune so Q sees Mods.Alt.
        Assert.False(hooks.HandleKey(0xA4, down: true, up: false));
        osDown.Add(0xA4);
        Assert.True(hooks.HandleKey(0x51, down: true, up: false)); // Q swallowed and starts English
        osDown.Add(0x51);
        Assert.Equal(["press:Dictate", "release:Dictate", "press:English"], events);
        Assert.True(hooks.HandleKey(0x51, down: false, up: true));
        osDown.Remove(0x51);
        Assert.False(hooks.HandleKey(0xA4, down: false, up: true));
        osDown.Remove(0xA4);
        Assert.Equal(["press:Dictate", "release:Dictate", "press:English", "release:English"], events);
    }

    [Fact]
    public void ShortcutHooksPruneStaleModifierWhenKeyUpWasLost()
    {
        var osDown = new HashSet<int>();
        var events = new List<string>();

        using var hooks = new ShortcutHooks(
            key => osDown.Contains((int)key),
            () => { },
            () => new Native.Target(10, 20, 30),
            installHooks: false)
        {
            Bindings = [(VoiceAction.Dictate, Shortcut.DefaultDictate)]
        };
        hooks.Pressed += (action, _) => events.Add($"press:{action}");

        // Ctrl pressed, then WM_KEYUP lost (e.g. UAC) so osDown no longer contains Ctrl.
        hooks.HandleKey(0xA2, down: true, up: false);
        osDown.Add(0xA2);
        osDown.Remove(0xA2); // lost key-up

        // Pressing Win alone must prune stale Ctrl and NOT arm Ctrl+Win.
        hooks.HandleKey(0x5B, down: true, up: false);
        osDown.Add(0x5B);
        Assert.False(hooks.IsArmed);
        hooks.FireHoldForTest();
        Assert.Empty(events);
    }

    [Fact]
    public void CohereBetaEngineDefaultsOffAndMapsCoarseFallbackDiagnostic()
    {
        var settings = new Settings();
        Assert.Equal("whisper", settings.LocalEngine);
        Assert.False(settings.UseCohereBeta);

        settings.LocalEngine = "cohere_beta";
        Assert.True(settings.UseCohereBeta);

        Assert.Equal("cohere_fallback", Settings.CoarseErrorCode("cohere_fallback"));
    }

    [Fact]
    public void CrispAsrAbiStructAndPinnedChecksumsMatchContract()
    {
        // crispasr_open_params_v1 (v2): 6 ints + int reserved[6] = 48 bytes exact.
        Assert.Equal(48, Marshal.SizeOf<CrispAsrNative.OpenParamsV2>());
        var p = CrispAsrNative.OpenParamsV2.Create(threads: 6, useGpu: true);
        Assert.Equal(2, p.AbiVersion);
        Assert.Equal(6, p.Threads);
        Assert.Equal(1, p.UseGpu);
        Assert.Equal(0, p.Verbosity);
        Assert.Equal(1, p.FlashAttn);
        Assert.Equal(-1, p.GpuLayers);

        Assert.Equal(504_498_240, CohereModel.NanoQ8.Bytes);
        Assert.Equal(64, CohereModel.NanoQ8.Sha256.Length);
        Assert.Equal(5, CrispAsrRuntime.Vulkan.Binaries.Count);
        Assert.Equal(4, CrispAsrRuntime.Cpu.Binaries.Count);
        // Never ship CrispASR's duplicate whisper.dll alias (avoids collision with Whisper.net).
        Assert.DoesNotContain(CrispAsrRuntime.Vulkan.Binaries, b => b.FileName.Equals("whisper.dll", StringComparison.OrdinalIgnoreCase));
        Assert.DoesNotContain(CrispAsrRuntime.Cpu.Binaries, b => b.FileName.Equals("whisper.dll", StringComparison.OrdinalIgnoreCase));
        Assert.All(CrispAsrRuntime.Vulkan.Binaries, b => Assert.Equal(64, b.Sha256.Length));
        Assert.All(CrispAsrRuntime.Cpu.Binaries, b => Assert.Equal(64, b.Sha256.Length));
    }

    [Fact]
    public void CrispAsrArchiveExtractionVerifiesChecksumsAndBlocksTraversal()
    {
        string temp = Path.Combine(Path.GetTempPath(), "sv-crisp-test-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(temp);
        try
        {
            byte[] payload = Encoding.UTF8.GetBytes("synthetic-crispasr-binary-payload");
            string sha = Convert.ToHexString(SHA256.HashData(payload));
            var expected = new[] { new PinnedBinary("crispasr.dll", payload.Length, sha) };

            string archive = Path.Combine(temp, "runtime.tar.gz");
            WriteTarGz(archive, [
                ("libcrispasr-win/bin/crispasr.dll", payload),
                ("libcrispasr-win/bin/whisper.dll", Encoding.UTF8.GetBytes("ignored-alias")),
                ("../evil.dll", Encoding.UTF8.GetBytes("must-not-extract")),
            ]);

            string okDir = Path.Combine(temp, "ok");
            Directory.CreateDirectory(okDir);
            CohereLocalSpeech.ExtractAndVerifyBinaries(archive, okDir, expected);
            Assert.True(File.Exists(Path.Combine(okDir, "crispasr.dll")));
            Assert.False(File.Exists(Path.Combine(okDir, "whisper.dll")));
            Assert.False(File.Exists(Path.Combine(temp, "evil.dll")));

            // Corrupt checksum must be rejected.
            string badDir = Path.Combine(temp, "bad");
            Directory.CreateDirectory(badDir);
            var wrongHash = new[] { new PinnedBinary("crispasr.dll", payload.Length, new string('0', 64)) };
            Assert.Throws<InvalidDataException>(() => CohereLocalSpeech.ExtractAndVerifyBinaries(archive, badDir, wrongHash));
        }
        finally
        {
            try { Directory.Delete(temp, recursive: true); } catch { }
        }
    }

    [Fact]
    public async Task CohereLocalSpeechFallsBackFromVulkanToCpuGuardsSilenceAndStreams()
    {
        string temp = Path.Combine(Path.GetTempPath(), "sv-cohere-unit-" + Guid.NewGuid().ToString("N"));
        string modelsDir = Path.Combine(temp, "models");
        string enginesDir = Path.Combine(temp, "engines");
        string vkDir = Path.Combine(enginesDir, "vulkan");
        Directory.CreateDirectory(modelsDir);
        Directory.CreateDirectory(vkDir);
        try
        {
            var fakeModel = new CohereModel("nano.gguf", new string('A', 64), 16, "Cohere Transcribe 2 Nano", "https://example.invalid/nano.gguf");
            File.WriteAllBytes(Path.Combine(modelsDir, fakeModel.File), new byte[16]);
            foreach (var bin in CrispAsrRuntime.Vulkan.Binaries)
            {
                using var fs = File.Create(Path.Combine(vkDir, bin.FileName));
                fs.SetLength(bin.Bytes);
            }

            var calls = new List<(bool UseGpu, string? Lang)>();
            var fakeBackend = new FakeCrispBackend(
                hasVulkan: true,
                onOpen: useGpu =>
                {
                    calls.Add((useGpu, null));
                    // Simulate Vulkan init failing, forcing automatic CPU fallback.
                    return useGpu ? null : new FakeCrispSession((pcm, lang) =>
                    {
                        calls.Add((false, lang));
                        return "  음, 내일 3시에 오늘 Meeting 확인해 줘.  ";
                    });
                });

            using var http = new HttpClient();
            using var cohere = new CohereLocalSpeech(http, fakeModel, modelsDir, enginesDir, cpuOnly: false, backend: fakeBackend);
            Assert.True(cohere.IsReady);
            Assert.Equal("auto", CohereLocalSpeech.MapLanguage("auto"));
            Assert.Equal("auto", CohereLocalSpeech.MapLanguage("ko"));
            Assert.Equal("en", CohereLocalSpeech.MapLanguage("en"));

            // Pure silence is rejected before calling native CrispASR (guards short-silence hallucinations).
            Assert.Equal("", await cohere.TranscribeAsync(Quiet(1.0), "auto", null, default));
            Assert.Empty(calls);

            // Real speech tries Vulkan first, falls back to CPU, strips filler, and formats Korean time.
            string text = await cohere.TranscribeAsync(Tone(1.0), "auto", null, default);
            Assert.Equal("내일 3시에 오늘 Meeting 확인해 줘.", text);
            Assert.Equal("CPU", cohere.ActiveDevice);
            Assert.Contains("CPU", cohere.EngineName);
            Assert.Equal([(true, null), (false, null), (false, "auto")], calls);

            // Streaming chunker works seamlessly over ILocalTranscriber.
            var streaming = new LocalStreamingSession(cohere, "en", default);
            byte[] longSpeech = [.. Tone(10.5), .. Quiet(0.4), .. Tone(1.5)];
            streaming.Append(longSpeech, longSpeech.Length);
            string? streamed = await streaming.FinishAsync(null);
            Assert.NotNull(streamed);
            Assert.Contains("Meeting", streamed);
            Assert.Contains(calls, c => c.Lang == "en");
        }
        finally
        {
            try { Directory.Delete(temp, recursive: true); } catch { }
        }
    }

    [Fact]
    public async Task LiveCohereCrispAsrIntegrationWhenEnabled()
    {
        if (Environment.GetEnvironmentVariable("SV_LIVE_CRISPASR_TEST") != "1") return;
        string modelsDir = Environment.GetEnvironmentVariable("SV_LIVE_MODELS_DIR") ?? @"C:\Users\Dan\.cache\crispasr";
        string fixturesDir = Environment.GetEnvironmentVariable("SV_LIVE_FIXTURES_DIR") ?? "";
        string reportPath = Environment.GetEnvironmentVariable("SV_LIVE_REPORT_PATH") ?? "";
        bool cpuOnly = Environment.GetEnvironmentVariable("SV_LIVE_CPU_ONLY") == "1";

        // Verify Whisper.net runtime options coexist with CrispASR in the same .NET 10 process.
        LocalSpeech.ConfigureRuntime();

        using var proc = System.Diagnostics.Process.GetCurrentProcess();
        long wsBefore = proc.WorkingSet64;
        long privBefore = proc.PrivateMemorySize64;

        using var http = new HttpClient();
        using var cohere = new CohereLocalSpeech(http, CohereModel.NanoQ8, modelsDir, cpuOnly: cpuOnly);
        Assert.True(cohere.IsReady, $"Cohere runtime or model not ready (model={cohere.IsModelReady}, runtime={cohere.IsRuntimeReady})");

        var sw = System.Diagnostics.Stopwatch.StartNew();
        await cohere.PrewarmAsync("auto", default);
        double prewarmMs = sw.Elapsed.TotalMilliseconds;
        Assert.True(cohere.Prewarmed);
        Assert.Equal(cpuOnly ? "CPU" : "Vulkan", cohere.ActiveDevice);

        proc.Refresh();
        long wsLoaded = proc.WorkingSet64;
        long privLoaded = proc.PrivateMemorySize64;

        byte[] LoadFixture48k(string name)
        {
            byte[] wav = File.ReadAllBytes(Path.Combine(fixturesDir, name));
            // 16 kHz mono Int16 WAV (44-byte header) upsampled 3x to 48 kHz mono Int16 (Sunday Voice capture rate).
            int samples16k = (wav.Length - 44) / 2;
            byte[] pcm48k = new byte[samples16k * 3 * 2];
            for (int i = 0; i < samples16k; i++)
            {
                short s = BinaryPrimitives.ReadInt16LittleEndian(wav.AsSpan(44 + i * 2));
                int dst = i * 6;
                BinaryPrimitives.WriteInt16LittleEndian(pcm48k.AsSpan(dst), s);
                BinaryPrimitives.WriteInt16LittleEndian(pcm48k.AsSpan(dst + 2), s);
                BinaryPrimitives.WriteInt16LittleEndian(pcm48k.AsSpan(dst + 4), s);
            }
            return pcm48k;
        }

        byte[] namesPcm = LoadFixture48k("names_fixture.wav");
        byte[] mixedPcm = LoadFixture48k("mixed_fixture.wav");
        byte[] silencePcm = LoadFixture48k("silence_5s.wav");

        sw.Restart();
        string namesOut = await cohere.TranscribeAsync(namesPcm, "en", null, default);
        double namesMs = sw.Elapsed.TotalMilliseconds;
        Assert.Contains("42", namesOut, StringComparison.OrdinalIgnoreCase);
        Assert.Contains("Lauren", namesOut, StringComparison.OrdinalIgnoreCase);
        Assert.Contains("Sunday", namesOut, StringComparison.OrdinalIgnoreCase);

        sw.Restart();
        string mixedOut = await cohere.TranscribeAsync(mixedPcm, "auto", null, default);
        double mixedMs = sw.Elapsed.TotalMilliseconds;
        Assert.True(TextCleanup.IsSupported(mixedOut));
        Assert.True(mixedOut.Length >= 10);

        sw.Restart();
        string silenceOut = await cohere.TranscribeAsync(silencePcm, "auto", null, default);
        double silenceMs = sw.Elapsed.TotalMilliseconds;
        Assert.Equal("", silenceOut);

        // 10 consecutive runs to check steady-state latency and memory leak stability.
        proc.Refresh();
        long wsLoopStart = proc.WorkingSet64;
        var loopMs = new List<double>(10);
        for (int i = 0; i < 10; i++)
        {
            sw.Restart();
            string r = await cohere.TranscribeAsync(namesPcm, "en", null, default);
            loopMs.Add(sw.Elapsed.TotalMilliseconds);
            Assert.Contains("Lauren", r, StringComparison.OrdinalIgnoreCase);
        }
        proc.Refresh();
        long wsLoopEnd = proc.WorkingSet64;
        long privLoopEnd = proc.PrivateMemorySize64;
        loopMs.Sort();

        if (!string.IsNullOrEmpty(reportPath))
        {
            var metrics = new
            {
                cpuOnly,
                activeDevice = cohere.ActiveDevice,
                engineName = cohere.EngineName,
                prewarmMs = Math.Round(prewarmMs, 1),
                namesFirstMs = Math.Round(namesMs, 1),
                mixedMs = Math.Round(mixedMs, 1),
                silenceMs = Math.Round(silenceMs, 1),
                steadyP50Ms = Math.Round(loopMs[loopMs.Count / 2], 1),
                steadyMaxMs = Math.Round(loopMs[^1], 1),
                wsBeforeMb = Math.Round(wsBefore / (1024.0 * 1024.0), 1),
                wsLoadedMb = Math.Round(wsLoaded / (1024.0 * 1024.0), 1),
                wsLoopEndMb = Math.Round(wsLoopEnd / (1024.0 * 1024.0), 1),
                ws10xDeltaMb = Math.Round((wsLoopEnd - wsLoopStart) / (1024.0 * 1024.0), 1),
                privBeforeMb = Math.Round(privBefore / (1024.0 * 1024.0), 1),
                privLoadedMb = Math.Round(privLoaded / (1024.0 * 1024.0), 1),
                privLoopEndMb = Math.Round(privLoopEnd / (1024.0 * 1024.0), 1),
                namesPass = true,
                mixedPass = true,
                silencePass = true,
            };
            File.WriteAllText(reportPath, System.Text.Json.JsonSerializer.Serialize(metrics, new System.Text.Json.JsonSerializerOptions { WriteIndented = true }));
        }
    }

    private static void WriteTarGz(string path, IEnumerable<(string Name, byte[] Data)> entries)
    {
        using var fs = File.Create(path);
        using var gz = new GZipStream(fs, CompressionLevel.Fastest);
        using var writer = new TarWriter(gz, TarEntryFormat.Pax);
        foreach (var (name, data) in entries)
        {
            var entry = new PaxTarEntry(TarEntryType.RegularFile, name)
            {
                DataStream = new MemoryStream(data),
            };
            writer.WriteEntry(entry);
        }
    }

    private sealed class FakeCrispBackend(bool hasVulkan, Func<bool, ICrispAsrSession?> onOpen) : ICrispAsrBackend
    {
        public bool HasVulkanLoader => hasVulkan;
        public ICrispAsrSession? TryOpen(string libraryDirectory, string modelPath, int threads, bool useGpu) => onOpen(useGpu);
    }

    private sealed class FakeCrispSession(Func<float[], string, string> transcribe) : ICrispAsrSession
    {
        public string BackendName => "cohere_v2";
        public string Transcribe(float[] pcm16k, string language) => transcribe(pcm16k, language);
        public void Dispose() { }
    }

    private sealed class StubLocalTranscriber(Func<byte[], CancellationToken, Task<string?>> detect) : ILocalTranscriber
    {
        public int DetectCalls { get; private set; }
        public List<string> TranscribeLanguages { get; } = [];
        public string EngineName => "Stub";
        public bool IsReady => true;
        public bool IsDownloading => false;
        public bool Prewarmed => true;
        public Task DownloadAsync(IProgress<int> progress, CancellationToken cancellation) => Task.CompletedTask;
        public Task PrewarmAsync(string language, CancellationToken cancellation) => Task.CompletedTask;
        public Task<string?> DetectLanguageAsync(byte[] audio, CancellationToken cancellation)
        {
            DetectCalls++;
            return detect(audio, cancellation);
        }
        public Task<string> TranscribeAsync(byte[] audio, string language, IProgress<int>? progress, CancellationToken cancellation)
        {
            TranscribeLanguages.Add(language);
            return Task.FromResult("ok");
        }
        public void Dispose() { }
    }

    [Fact]
    public void UpdateCheckerDetectsOutdatedVersionsVerifiesShaAndAvoidsEmDashes()
    {
        const string apiJson = """
        {
          "windows": {
            "stable": {
              "version": "0.1.12",
              "file": "SundayVoice-Windows-0.1.12-x64-Setup.exe",
              "sha256": "6c8a29b12bbe71da07c848125d4508424959c906de3331c8f7b384f79b9fb51c",
              "downloadUrl": "https://voice.sundayable.com/download/windows",
              "installPageUrl": {
                "en": "https://voice.sundayable.com/install#windows-beta",
                "ko": "https://voice.sundayable.com/ko/install#windows-beta"
              }
            },
            "beta": {
              "version": "0.1.13",
              "file": "SundayVoice-Windows-0.1.13-x64-Setup.exe",
              "sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
              "downloadUrl": "https://voice.sundayable.com/download/windows?channel=beta"
            },
            "minRecommendedVersion": "0.1.12"
          }
        }
        """;

        var oldStable = UpdateChecker.ParseVersionApiResponse(apiJson, "stable", korean: false, new Version(0, 1, 10));
        Assert.NotNull(oldStable);
        Assert.Equal("0.1.12", oldStable!.Version);
        Assert.True(oldStable.IsRecommended);
        Assert.Equal("https://voice.sundayable.com/download/windows", oldStable.DownloadUrl);
        Assert.Equal("https://voice.sundayable.com/updates#windows-v0.1.12", oldStable.WhatsNewUrl);

        Assert.Null(UpdateChecker.ParseVersionApiResponse(apiJson, "stable", korean: false, new Version(0, 1, 12)));

        var betaUpdate = UpdateChecker.ParseVersionApiResponse(apiJson, "beta", korean: true, new Version(0, 1, 12));
        Assert.NotNull(betaUpdate);
        Assert.Equal("0.1.13", betaUpdate!.Version);
        Assert.Equal("https://voice.sundayable.com/ko/updates#windows-v0.1.13", betaUpdate.WhatsNewUrl);

        var legacy = UpdateChecker.ParseLegacyFeedResponse(
            """{"version":"0.1.12","sha256":"6c8a29b12bbe71da07c848125d4508424959c906de3331c8f7b384f79b9fb51c"}""",
            "stable",
            korean: true,
            new Version(0, 1, 10));
        Assert.NotNull(legacy);
        Assert.Equal("0.1.12", legacy!.Version);

        var now = new DateTimeOffset(2026, 12, 14, 17, 0, 0, TimeSpan.Zero);
        Assert.True(UpdateChecker.ShouldShowBalloon("0.1.12", null, null, now));
        Assert.False(UpdateChecker.ShouldShowBalloon("0.1.12", "0.1.12", now.AddHours(-2), now));
        Assert.True(UpdateChecker.ShouldShowBalloon("0.1.12", "0.1.12", now.AddHours(-25), now));
        Assert.True(UpdateChecker.ShouldShowBalloon("0.1.13", "0.1.12", now.AddHours(-1), now));
        Assert.Equal("Sunday Voice/0.1.12 (Windows)", UpdateChecker.BuildUserAgent("0.1.12"));

        string tempFile = Path.Combine(Path.GetTempPath(), $"sv-sha-{Guid.NewGuid():N}.bin");
        try
        {
            byte[] payload = Encoding.UTF8.GetBytes("sunday-voice-installer-test");
            File.WriteAllBytes(tempFile, payload);
            string expectedHex = Convert.ToHexString(SHA256.HashData(payload)).ToLowerInvariant();
            Assert.True(UpdateChecker.VerifySha256(tempFile, expectedHex));
            Assert.False(UpdateChecker.VerifySha256(tempFile, new string('0', 64)));
        }
        finally
        {
            if (File.Exists(tempFile)) File.Delete(tempFile);
        }

        string[] newKeys =
        [
            "update.banner.title",
            "update.banner.body",
            "update.banner.action",
            "update.banner.badge",
            "update.banner.downloading",
            "update.balloon.title",
            "update.balloon.body",
            "menu.updateAvailable",
            "hud.button.whatsNew",
        ];
        foreach (string lang in new[] { "en", "ko" })
        {
            Strings.SetLanguage(lang);
            foreach (string k in newKeys)
            {
                string val = Strings.Get(k);
                Assert.False(string.IsNullOrWhiteSpace(val), $"Missing string {k} ({lang})");
                Assert.NotEqual(k, val);
                Assert.DoesNotContain("\u2014", val);
            }
        }
    }
}
