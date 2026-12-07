using System.ComponentModel;
using System.Runtime.InteropServices;

namespace SundayVoice;

internal static partial class Native
{
    internal readonly record struct Target(nint Window, nint Focus, uint Thread);
    [StructLayout(LayoutKind.Sequential)] internal struct KeyHookData { internal uint Key, Scan, Flags, Time; internal nint Extra; }
    [StructLayout(LayoutKind.Sequential)] internal struct MouseHookData { internal Point Point; internal uint MouseData, Flags, Time; internal nint Extra; }
    [StructLayout(LayoutKind.Sequential)] private struct ThreadInfo
    {
        internal uint Size, Flags;
        internal nint Active, Focus, Capture, MenuOwner, MoveSize, Caret;
        internal Rectangle CaretRect;
    }
    [StructLayout(LayoutKind.Sequential)] private struct Input { internal uint Type; internal InputUnion Data; }
    [StructLayout(LayoutKind.Explicit)] private struct InputUnion
    {
        [FieldOffset(0)] internal KeyInput Key;
        [FieldOffset(0)] internal MouseInput Mouse;
    }
    [StructLayout(LayoutKind.Sequential)] private struct KeyInput { internal ushort Key, Scan; internal uint Flags, Time; internal nint Extra; }
    [StructLayout(LayoutKind.Sequential)] private struct MouseInput { internal int X, Y; internal uint Data, Flags, Time; internal nint Extra; }
    internal delegate nint Hook(int code, nint message, nint data);

    [DllImport("kernel32", CharSet = CharSet.Unicode)] internal static extern nint GetModuleHandle(string? name);
    [DllImport("user32", SetLastError = true)] internal static extern nint SetWindowsHookEx(int type, Hook hook, nint module, uint threadId);
    [DllImport("user32")] internal static extern bool UnhookWindowsHookEx(nint hook);
    [DllImport("user32")] internal static extern nint CallNextHookEx(nint hook, int code, nint wParam, nint lParam);
    [DllImport("user32")] private static extern short GetAsyncKeyState(int key);
    [DllImport("user32")] private static extern nint GetForegroundWindow();
    [DllImport("user32")] private static extern uint GetWindowThreadProcessId(nint window, nint processId);
    [DllImport("user32")] private static extern bool GetGUIThreadInfo(uint thread, ref ThreadInfo info);
    [DllImport("user32")] private static extern uint SendInput(uint count, Input[] inputs, int stride);
    [DllImport("user32")] internal static extern uint GetClipboardSequenceNumber();
    [DllImport("user32", CharSet = CharSet.Unicode)] private static extern int GetClassName(nint window, char[] className, int maxCount);
    [DllImport("user32", EntryPoint = "GetWindowLongPtrW")] private static extern nint GetWindowStyle(nint window, int index);

    [DllImport("user32", SetLastError = true)] private static extern bool RegisterHotKey(nint window, int id, uint modifiers, uint key);
    [DllImport("user32")] private static extern bool UnregisterHotKey(nint window, int id);
    [DllImport("user32")] private static extern uint GetWindowThreadProcessId(nint window, out uint processId);

    [DllImport("user32")] private static extern int GetSystemMetrics(int index);

    /// SM_CMOUSEBUTTONS: the largest button count among attached mice (5 = has both side buttons).
    internal static int MouseButtonCount() => GetSystemMetrics(43);

    internal static bool Down(Keys key) => GetAsyncKeyState((int)key) < 0;

    /// True when no other app has registered this key combination as a global hotkey.
    internal static bool HotkeyFree(Mods mods, int key)
    {
        uint flags = 0x4000;
        if (mods.HasFlag(Mods.Alt)) flags |= 1;
        if (mods.HasFlag(Mods.Ctrl)) flags |= 2;
        if (mods.HasFlag(Mods.Shift)) flags |= 4;
        if (mods.HasFlag(Mods.Win)) flags |= 8;
        if (!RegisterHotKey(0, 0x5356, flags, (uint)key)) return Marshal.GetLastWin32Error() != 1409;
        UnregisterHotKey(0, 0x5356);
        return true;
    }

    // VK 0xE8 is unassigned. Injecting it while Win or Alt is down marks the modifier as "used".
    internal static void SuppressMenu() =>
        SendInput(2, [Key((Keys)0xE8, false), Key((Keys)0xE8, true)], Marshal.SizeOf<Input>());

    internal static bool EnterKeystroke() =>
        SendInput(2, [Key(Keys.Return, false), Key(Keys.Return, true)], Marshal.SizeOf<Input>()) == 2;

    internal static string? ProcessName(nint window)
    {
        if (window == 0 || GetWindowThreadProcessId(window, out uint id) == 0 || id == 0) return null;
        try { using var process = System.Diagnostics.Process.GetProcessById((int)id); return process.ProcessName; }
        catch (Exception error) when (error is ArgumentException or InvalidOperationException or Win32Exception) { return null; }
    }

    internal static Target Foreground()
    {
        nint window = GetForegroundWindow();
        if (window == 0) return default;
        uint thread = GetWindowThreadProcessId(window, 0);
        var info = new ThreadInfo { Size = (uint)Marshal.SizeOf<ThreadInfo>() };
        nint focus = thread != 0 && GetGUIThreadInfo(thread, ref info) ? info.Focus : 0;
        return new(window, focus, thread);
    }

    internal static bool SameWindow(Target expected, Target current) =>
        expected.Window != 0 && current.Window == expected.Window;

    internal static bool IsNativePassword(Target target)
    {
        if (target.Focus == 0) return false;
        var name = new char[80];
        int length = GetClassName(target.Focus, name, name.Length);
        return length > 0 && new string(name, 0, length).Equals("Edit", StringComparison.OrdinalIgnoreCase)
            && (GetWindowStyle(target.Focus, -16) & 0x20) != 0;
    }

    internal static bool PasteKeystroke()
    {
        Input[] inputs = [Key(Keys.ControlKey, false), Key(Keys.V, false), Key(Keys.V, true), Key(Keys.ControlKey, true)];
        uint sent = SendInput((uint)inputs.Length, inputs, Marshal.SizeOf<Input>());
        if (sent > 0 && sent < inputs.Length)
            SendInput(2, [Key(Keys.V, true), Key(Keys.ControlKey, true)], Marshal.SizeOf<Input>());
        return sent == inputs.Length;
    }

    private static Input Key(Keys key, bool up) => new()
    {
        Type = 1,
        Data = new() { Key = new() { Key = (ushort)key, Flags = up ? 2u : 0u } }
    };
}
