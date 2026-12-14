using System.Runtime.InteropServices;

namespace SundayVoice;

internal static class Paste
{
    private const string ExcludeClipboardHistory = "ExcludeClipboardContentFromMonitorProcessing";
    private const int RestoreDelayMilliseconds = 400;
    private static CancellationTokenSource? pendingRestore;

    internal static async Task<bool> InsertAsync(Native.Target target, string text, bool restore = true)
    {
        for (int i = 0; i < 60 && ModifiersDown(); i++) await Task.Delay(8);
        if (!HasTarget(target) || ModifiersDown()) return false;

        CancelPendingRestore();

        IDataObject? previous = null;
        uint sequence;
        try
        {
            uint initial = Native.GetClipboardSequenceNumber();
            if (restore) previous = Snapshot(Clipboard.GetDataObject());
            if (!HasTarget(target) || initial != Native.GetClipboardSequenceNumber()) return false;
            var data = new DataObject(DataFormats.UnicodeText, text);
            data.SetData(ExcludeClipboardHistory, false, new MemoryStream([0, 0, 0, 0]));
            Clipboard.SetDataObject(data, true, 5, 15);
            sequence = Native.GetClipboardSequenceNumber();
        }
        catch (ExternalException) { return false; }

        bool sent = HasTarget(target) && !ModifiersDown() && Native.GetClipboardSequenceNumber() == sequence && Native.PasteKeystroke();
        if (restore)
        {
            if (sent) ScheduleRestore(previous, sequence);
            else await RestoreNowAsync(previous, sequence, CancellationToken.None);
        }
        return sent;
    }

    internal static void CancelPendingRestore()
    {
        var existing = Interlocked.Exchange(ref pendingRestore, null);
        if (existing is null) return;
        try { existing.Cancel(); }
        catch (ObjectDisposedException) { }
        finally { existing.Dispose(); }
    }

    private static void ScheduleRestore(IDataObject? previous, uint sequence)
    {
        CancelPendingRestore();
        var cts = new CancellationTokenSource();
        pendingRestore = cts;
        _ = RestoreAfterDelayAsync(previous, sequence, cts);
    }

    private static async Task RestoreAfterDelayAsync(IDataObject? previous, uint sequence, CancellationTokenSource cts)
    {
        try
        {
            await Task.Delay(RestoreDelayMilliseconds, cts.Token);
            await RestoreNowAsync(previous, sequence, cts.Token);
        }
        catch (OperationCanceledException) { }
        catch (Exception error) when (error is ExternalException or ThreadStateException) { }
        finally
        {
            if (ReferenceEquals(Interlocked.CompareExchange(ref pendingRestore, null, cts), cts))
                cts.Dispose();
        }
    }

    private static async Task RestoreNowAsync(IDataObject? previous, uint sequence, CancellationToken cancellation)
    {
        for (int attempt = 0; attempt < 4 && !cancellation.IsCancellationRequested && Native.GetClipboardSequenceNumber() == sequence; attempt++)
        {
            try
            {
                if (previous is null) Clipboard.Clear();
                else Clipboard.SetDataObject(previous, true, 1, 0);
                break;
            }
            catch (ExternalException) { await Task.Delay(35, cancellation); }
        }
    }

    // Clipboard.GetDataObject() is a live view of the clipboard, so restoring it after
    // our own SetDataObject would put the dictated text back. Copy every native format
    // into a detached DataObject before we replace the clipboard.
    private static IDataObject? Snapshot(IDataObject? live)
    {
        if (live is null) return null;
        var copy = new DataObject();
        bool any = false;
        foreach (string format in live.GetFormats(false))
        {
            if (format == ExcludeClipboardHistory) continue;
            try
            {
                object? value = live.GetData(format, false);
                if (value is null) continue;
                if (value is MemoryStream stream) value = new MemoryStream(stream.ToArray());
                copy.SetData(format, false, value);
                any = true;
            }
            catch (Exception error) when (error is ExternalException or NotSupportedException
                or InvalidOperationException or ArgumentException or System.Runtime.Serialization.SerializationException) { }
        }
        if (!any) return null;
        copy.SetData(ExcludeClipboardHistory, false, new MemoryStream([0, 0, 0, 0]));
        return copy;
    }

    internal static bool TargetMatches(Native.Target target, Native.Target current, Func<Native.Target, bool> isPassword) =>
        Native.SameWindow(target, current)
        && !isPassword(target)
        && (current.Focus == 0 || !isPassword(current));

    private static bool HasTarget(Native.Target target) =>
        TargetMatches(target, Native.Foreground(), Native.IsNativePassword);

    private static bool ModifiersDown() => Native.Down(Keys.ControlKey) || Native.Down(Keys.ShiftKey)
        || Native.Down(Keys.Menu) || Native.Down(Keys.LWin) || Native.Down(Keys.RWin);
}
