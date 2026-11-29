using System.ComponentModel;
using System.Runtime.InteropServices;

namespace SundayVoice;

internal sealed class PushToTalkHooks : IDisposable
{
    private readonly Native.Hook keyboardCallback;
    private readonly Native.Hook mouseCallback;
    private nint keyboard;
    private nint mouse;
    private bool keyboardHeld;
    private int mouseHeld;
    private int active;
    private bool disposed;

    internal int MouseButton { get; set; }
    internal event Action<Native.Target>? Pressed;
    internal event Action? Released;

    internal PushToTalkHooks()
    {
        keyboardCallback = Keyboard;
        mouseCallback = Mouse;
        nint module = Native.GetModuleHandle(null);
        keyboard = Native.SetWindowsHookEx(13, keyboardCallback, module, 0);
        mouse = Native.SetWindowsHookEx(14, mouseCallback, module, 0);
        if (keyboard != 0 && mouse != 0) return;
        int cause = Marshal.GetLastWin32Error();
        Dispose();
        throw new Win32Exception(cause);
    }

    private nint Keyboard(int code, nint message, nint pointer)
    {
        if (code >= 0)
        {
            var data = Marshal.PtrToStructure<Native.KeyHookData>(pointer);
            if ((data.Flags & 0x10) == 0 && data.Key == (uint)Keys.F9)
            {
                if (message is 0x100 or 0x104 && (keyboardHeld || (Native.Down(Keys.ControlKey) && Native.Down(Keys.ShiftKey)
                    && !Native.Down(Keys.Menu) && !Native.Down(Keys.LWin) && !Native.Down(Keys.RWin))))
                {
                    if (!keyboardHeld) Start(1);
                    keyboardHeld = true;
                    return 1;
                }
                if (message is 0x101 or 0x105 && keyboardHeld)
                {
                    keyboardHeld = false;
                    Stop(1);
                    return 1;
                }
            }
        }
        return Native.CallNextHookEx(0, code, message, pointer);
    }

    private nint Mouse(int code, nint message, nint pointer)
    {
        if (code >= 0 && message is 0x20B or 0x20C)
        {
            var data = Marshal.PtrToStructure<Native.MouseHookData>(pointer);
            int button = (int)(data.MouseData >> 16);
            if ((data.Flags & 1) == 0 && button != 0 && (button == MouseButton || button == mouseHeld))
            {
                if (message == 0x20B && mouseHeld == 0)
                {
                    mouseHeld = button;
                    Start(2);
                }
                else if (message == 0x20C && mouseHeld == button)
                {
                    mouseHeld = 0;
                    Stop(2);
                }
                return 1;
            }
        }
        return Native.CallNextHookEx(0, code, message, pointer);
    }

    private void Start(int trigger)
    {
        if (active != 0) return;
        active = trigger;
        Pressed?.Invoke(Native.Foreground());
    }

    private void Stop(int trigger)
    {
        if (active != trigger) return;
        active = 0;
        Released?.Invoke();
    }

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        if (keyboard != 0) Native.UnhookWindowsHookEx(keyboard);
        if (mouse != 0) Native.UnhookWindowsHookEx(mouse);
    }
}

internal static class Native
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

    internal static bool Down(Keys key) => GetAsyncKeyState((int)key) < 0;

    internal static Target Foreground()
    {
        nint window = GetForegroundWindow();
        if (window == 0) return default;
        uint thread = GetWindowThreadProcessId(window, 0);
        var info = new ThreadInfo { Size = (uint)Marshal.SizeOf<ThreadInfo>() };
        return thread != 0 && GetGUIThreadInfo(thread, ref info) ? new(window, info.Focus, thread) : default;
    }

    internal static bool IsNativePassword(Target target)
    {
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
