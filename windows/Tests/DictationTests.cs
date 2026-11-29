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
}
