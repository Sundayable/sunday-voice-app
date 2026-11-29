using System.Runtime.InteropServices;

namespace SundayVoice;

internal static class Paste
{
    private const string ExcludeClipboardHistory = "ExcludeClipboardContentFromMonitorProcessing";

    internal static async Task<bool> InsertAsync(Native.Target target, string text)
    {
        for (int i = 0; i < 20 && ModifiersDown(); i++) await Task.Delay(25);
        if (!HasTarget(target) || ModifiersDown()) return false;

        IDataObject? previous;
        uint sequence;
        try
        {
            uint initial = Native.GetClipboardSequenceNumber();
            previous = Clipboard.GetDataObject();
            if (!HasTarget(target) || initial != Native.GetClipboardSequenceNumber()) return false;
            var data = new DataObject(DataFormats.UnicodeText, text);
            data.SetData(ExcludeClipboardHistory, false, new MemoryStream([0, 0, 0, 0]));
            Clipboard.SetDataObject(data, true, 1, 0);
            sequence = Native.GetClipboardSequenceNumber();
        }
        catch (ExternalException) { return false; }

        bool sent = false;
        try
        {
            sent = HasTarget(target) && !ModifiersDown() && Native.GetClipboardSequenceNumber() == sequence && Native.PasteKeystroke();
            if (sent) await Task.Delay(400);
            return sent;
        }
        finally
        {
            for (int attempt = 0; attempt < 4 && Native.GetClipboardSequenceNumber() == sequence; attempt++)
            {
                try
                {
                    if (previous is null) Clipboard.Clear();
                    else Clipboard.SetDataObject(previous, true, 1, 0);
                    break;
                }
                catch (ExternalException) { await Task.Delay(35); }
            }
        }
    }

    private static bool HasTarget(Native.Target target) => target.Window != 0 && target.Focus != 0
        && Native.Foreground() == target && !Native.IsNativePassword(target);

    private static bool ModifiersDown() => Native.Down(Keys.ControlKey) || Native.Down(Keys.ShiftKey)
        || Native.Down(Keys.Menu) || Native.Down(Keys.LWin) || Native.Down(Keys.RWin);
}
