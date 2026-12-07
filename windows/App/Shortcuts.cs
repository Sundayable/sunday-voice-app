using System.ComponentModel;
using System.Globalization;
using System.Runtime.InteropServices;
using static SundayVoice.Strings;

namespace SundayVoice;

internal enum VoiceAction { Dictate, English }

[Flags]
internal enum Mods { None = 0, Ctrl = 1, Alt = 2, Shift = 4, Win = 8, RightCtrl = 16, RightAlt = 32 }

/// A push-to-talk trigger: a key with modifiers, a modifier-only chord (held), or a mouse button.
internal readonly record struct Shortcut(Mods Mods, int Key, int Mouse)
{
    internal const int MouseBack = 1, MouseForward = 2, MouseMiddle = 3;
    internal static readonly Shortcut DefaultDictate = new(Mods.Ctrl | Mods.Win, 0, 0);
    internal static readonly Shortcut DefaultEnglish = new(Mods.Ctrl | Mods.Win | Mods.Shift, 0, 0);

    internal bool IsEmpty => Mods == Mods.None && Key == 0 && Mouse == 0;
    internal bool ModifierOnly => Key == 0 && Mouse == 0 && Mods != Mods.None;

    public override string ToString() => $"{(int)Mods}:{Key}:{Mouse}";

    internal static Shortcut? Parse(string? text)
    {
        var parts = text?.Split(':');
        if (parts is not { Length: 3 } || !int.TryParse(parts[0], NumberStyles.None, CultureInfo.InvariantCulture, out int mods)
            || !int.TryParse(parts[1], NumberStyles.None, CultureInfo.InvariantCulture, out int key)
            || !int.TryParse(parts[2], NumberStyles.None, CultureInfo.InvariantCulture, out int mouse)) return null;
        var shortcut = new Shortcut((Mods)mods, key, mouse);
        return shortcut.IsEmpty || mouse is < 0 or > 3 || key is < 0 or > 255 ? null : shortcut;
    }

    internal string[] Caps()
    {
        if (Mouse != 0) return [Get(Mouse switch { MouseBack => "keyname.mouseSide1", MouseForward => "keyname.mouseSide2", _ => "keyname.mouseMiddle" })];
        var caps = new List<string>();
        if (Mods.HasFlag(Mods.RightCtrl)) caps.Add(Get("keyname.rightCtrl"));
        if (Mods.HasFlag(Mods.RightAlt)) caps.Add(Get("keyname.rightAlt"));
        if (Mods.HasFlag(Mods.Ctrl)) caps.Add("Ctrl");
        if (Mods.HasFlag(Mods.Win)) caps.Add("Win");
        if (Mods.HasFlag(Mods.Alt)) caps.Add("Alt");
        if (Mods.HasFlag(Mods.Shift)) caps.Add("Shift");
        if (Key != 0) caps.Add(KeyName(Key));
        return [.. caps];
    }

    internal string Display => string.Join(" + ", Caps());

    private static string KeyName(int key) => key switch
    {
        0x13 => "Pause", 0x2D => "Insert", 0x2E => "Delete", 0x91 => "Scroll Lock", 0x5D => "Menu", 0x14 => "Caps Lock",
        0x20 => "Space", 0x0D => "Enter", 0x09 => "Tab", 0x08 => "Backspace", 0x1B => "Esc",
        0xBA => ";", 0xBB => "=", 0xBC => ",", 0xBD => "-", 0xBE => ".", 0xBF => "/", 0xC0 => "`", 0xDB => "[", 0xDC => "\\", 0xDD => "]", 0xDE => "'",
        >= 0x30 and <= 0x39 => ((char)key).ToString(),
        >= 0x41 and <= 0x5A => ((char)key).ToString(),
        >= 0x60 and <= 0x69 => "Num " + (key - 0x60),
        _ => ((Keys)key).ToString()
    };

    /// Returns a warning string key when the shortcut would break typing or collides with Windows, otherwise null.
    internal string? Problem()
    {
        if (Mouse != 0) return null;
        if (ModifierOnly) return Mods is Mods.Shift or Mods.Win ? "keys.typingKey" : null;
        bool function = Key is >= 0x70 and <= 0x87;
        bool spare = function || Key is 0x13 or 0x2D or 0x91 or 0x5D;
        Mods generic = Mods & (Mods.Ctrl | Mods.Alt | Mods.Shift | Mods.Win);
        if ((generic is Mods.None or Mods.Shift) && !spare) return "keys.typingKey";
        if (generic.HasFlag(Mods.Win)) return "keys.takenByApp";
        if (generic == Mods.Alt && Key is 0x09 or 0x73 or 0x1B or 0x20) return "keys.takenByApp";
        if (generic is Mods.Ctrl or (Mods.Ctrl | Mods.Shift) && Key == 0x1B) return "keys.takenByApp";
        if (generic == Mods.Ctrl && Key is >= 0x30 and <= 0x5A) return "keys.takenByApp";
        if (Key is >= 0xAD and <= 0xB7 || Key == 0x2C) return "keys.takenByApp";
        if (generic != Mods.None && !Native.HotkeyFree(generic, Key)) return "keys.takenByApp";
        return null;
    }
}

/// Low-level keyboard and mouse hooks for push-to-talk and the shortcut recorder.
internal sealed class ShortcutHooks : IDisposable
{
    private const int HoldMilliseconds = 180;
    private static readonly int[] ModifierKeys = [0xA0, 0xA1, 0xA2, 0xA3, 0xA4, 0xA5, 0x5B, 0x5C];
    private readonly Func<Keys, bool> isDown;
    private readonly Action suppressMenu;
    private readonly Func<Native.Target> foreground;
    private readonly Native.Hook keyboardCallback;
    private readonly Native.Hook mouseCallback;
    private readonly System.Windows.Forms.Timer hold = new() { Interval = HoldMilliseconds };
    private readonly System.Windows.Forms.Timer captureTimeout = new() { Interval = 10_000 };
    private readonly HashSet<int> modifiers = [];
    private readonly HashSet<int> keys = [];
    private nint keyboard, mouse;
    private (VoiceAction Action, Shortcut Shortcut)? armed, active;
    private int activeKey, activeMouse;
    private bool capturing, captureSawKey;
    private readonly HashSet<int> captureModifiers = [];
    private readonly HashSet<int> captureSeen = [];
    private int swallowUp, swallowMouseUp;
    private bool disposed;

    internal IReadOnlyList<(VoiceAction Action, Shortcut Shortcut)> Bindings { get; set; } = [];
    internal Func<VoiceAction, bool> Allowed { get; set; } = _ => true;
    internal event Action<VoiceAction, Native.Target>? Pressed;
    internal event Action<VoiceAction>? Released;
    internal event Action<VoiceAction>? Cancelled;
    internal event Action<Shortcut?, bool>? Captured;

    internal ShortcutHooks() : this(Native.Down, Native.SuppressMenu, Native.Foreground, installHooks: true) { }

    internal ShortcutHooks(Func<Keys, bool> isDown, Action suppressMenu, Func<Native.Target> foreground, bool installHooks)
    {
        this.isDown = isDown;
        this.suppressMenu = suppressMenu;
        this.foreground = foreground;
        keyboardCallback = Keyboard;
        mouseCallback = Mouse;
        hold.Tick += (_, _) => Fire();
        captureTimeout.Tick += (_, _) => FinishCapture(null, timedOut: true);
        if (!installHooks) return;
        nint module = Native.GetModuleHandle(null);
        keyboard = Native.SetWindowsHookEx(13, keyboardCallback, module, 0);
        mouse = Native.SetWindowsHookEx(14, mouseCallback, module, 0);
        if (keyboard != 0 && mouse != 0) return;
        int cause = Marshal.GetLastWin32Error();
        Dispose();
        throw new Win32Exception(cause);
    }

    internal bool Capturing => capturing;
    internal bool IsArmed => armed is not null;

    internal void BeginCapture()
    {
        Disarm();
        capturing = true;
        captureSawKey = false;
        captureModifiers.Clear();
        captureSeen.Clear();
        captureTimeout.Stop();
        captureTimeout.Start();
    }

    internal void CancelCapture()
    {
        if (!capturing) return;
        capturing = false;
        captureTimeout.Stop();
    }

    private void FinishCapture(Shortcut? shortcut, bool timedOut = false)
    {
        if (!capturing) return;
        capturing = false;
        captureTimeout.Stop();
        Captured?.Invoke(shortcut, timedOut);
    }

    private Mods Current()
    {
        Mods mods = Mods.None;
        if (modifiers.Contains(0xA2) || modifiers.Contains(0xA3)) mods |= Mods.Ctrl;
        if (modifiers.Contains(0xA4) || modifiers.Contains(0xA5)) mods |= Mods.Alt;
        if (modifiers.Contains(0xA0) || modifiers.Contains(0xA1)) mods |= Mods.Shift;
        if (modifiers.Contains(0x5B) || modifiers.Contains(0x5C)) mods |= Mods.Win;
        return mods;
    }

    private static Mods Single(int key) => key switch
    {
        0xA3 => Mods.RightCtrl, 0xA5 => Mods.RightAlt, 0xA2 => Mods.Ctrl, 0xA4 => Mods.Alt, 0xA0 or 0xA1 => Mods.Shift, _ => Mods.Win
    };

    private bool ChordHeld(Shortcut shortcut, bool exact)
    {
        if (keys.Count != 0) return false;
        if (shortcut.Mods == Mods.RightCtrl) return modifiers.SetEquals([0xA3]) || (!exact && modifiers.Contains(0xA3));
        if (shortcut.Mods == Mods.RightAlt) return modifiers.SetEquals([0xA5]) || (!exact && modifiers.Contains(0xA5));
        Mods current = Current();
        return exact ? current == shortcut.Mods : (current & shortcut.Mods) == shortcut.Mods;
    }

    private void Prune(int? arrivingDownKey = null, int? arrivingUpKey = null)
    {
        // WH_KEYBOARD_LL fires before the kernel updates GetAsyncKeyState for the arriving key.
        // Never evict the key currently arriving as WM_KEYDOWN, and never re-add one arriving as WM_KEYUP.
        modifiers.RemoveWhere(key => key != arrivingDownKey && !isDown((Keys)key));
        keys.RemoveWhere(key => key != arrivingDownKey && !isDown((Keys)key));
        foreach (int mod in ModifierKeys)
            if (mod != arrivingUpKey && isDown((Keys)mod)) modifiers.Add(mod);
    }

    private nint Keyboard(int code, nint message, nint pointer)
    {
        if (code < 0) return Native.CallNextHookEx(0, code, message, pointer);
        var data = Marshal.PtrToStructure<Native.KeyHookData>(pointer);
        if ((data.Flags & 0x10) != 0) return Native.CallNextHookEx(0, code, message, pointer);
        int key = (int)data.Key;
        bool down = message is 0x100 or 0x104, up = message is 0x101 or 0x105;
        return HandleKey(key, down, up) ? 1 : Native.CallNextHookEx(0, code, message, pointer);
    }

    internal bool HandleKey(int key, bool down, bool up)
    {
        bool modifier = ModifierKeys.Contains(key);
        if (down && !modifier && !keys.Contains(key)) Prune(arrivingDownKey: key);
        if (capturing) return CaptureKey(key, down, up, modifier);
        if (!down && key == swallowUp) { swallowUp = 0; return true; }

        if (modifier)
        {
            if (down) modifiers.Add(key); else if (up) modifiers.Remove(key);
            if (active is { } current && current.Shortcut.ModifierOnly && up && !ChordHeld(current.Shortcut, exact: false)) Stop();
            else if (active is null) Arm(arrivingDownKey: down ? key : null, arrivingUpKey: up ? key : null);
            return false;
        }

        if (down)
        {
            if (active is not null && activeKey == key) return true;
            keys.Add(key);
            if (armed is not null) Disarm();
            if (active is { } current && current.Shortcut.ModifierOnly)
            {
                var action = current.Action;
                active = null;
                Cancelled?.Invoke(action);
                return false;
            }
            if (active is null)
            {
                Mods mods = Current();
                foreach (var binding in Bindings)
                {
                    if (binding.Shortcut.Key != key || binding.Shortcut.Mouse != 0 || binding.Shortcut.Mods != mods || !Allowed(binding.Action)) continue;
                    activeKey = key;
                    Start(binding);
                    return true;
                }
            }
            return false;
        }
        if (up)
        {
            keys.Remove(key);
            if (active is not null && activeKey == key)
            {
                activeKey = 0;
                Stop();
                return true;
            }
        }
        return false;
    }

    private bool CaptureKey(int key, bool down, bool up, bool modifier)
    {
        if (modifier)
        {
            if (down)
            {
                modifiers.Add(key);
                captureModifiers.Add(key);
                // Mark Win/Alt as used right away so releasing them in any order never opens Start or a menu bar.
                if (key is 0x5B or 0x5C or 0xA4 or 0xA5 && captureSeen.Add(key)) suppressMenu();
                else captureSeen.Add(key);
                return false;
            }
            if (!up) return false;
            modifiers.Remove(key);
            captureModifiers.Remove(key);
            if (captureModifiers.Count != 0 || captureSawKey || captureSeen.Count == 0) return false;
            Mods mods = captureSeen.Count == 1 ? Single(captureSeen.First()) : Mods.None;
            if (mods == Mods.None)
                foreach (int seen in captureSeen) mods |= Single(seen) switch { Mods.RightCtrl => Mods.Ctrl, Mods.RightAlt => Mods.Alt, var m => m };
            FinishCapture(new Shortcut(mods, 0, 0));
            return false;
        }
        if (down)
        {
            if (key == 0x1B && Current() == Mods.None) { swallowUp = key; FinishCapture(null); return true; }
            captureSawKey = true;
            swallowUp = key;
            Mods mods = Current();
            FinishCapture(new Shortcut(mods, key, 0));
            if ((mods & (Mods.Win | Mods.Alt)) != 0) suppressMenu();
            return true;
        }
        if (up && key == swallowUp) { swallowUp = 0; return true; }
        return true;
    }

    private void Arm(int? arrivingDownKey = null, int? arrivingUpKey = null)
    {
        if (capturing) return;
        Prune(arrivingDownKey, arrivingUpKey);
        (VoiceAction, Shortcut)? best = null;
        int bestCount = -1;
        foreach (var binding in Bindings)
        {
            if (!binding.Shortcut.ModifierOnly || !Allowed(binding.Action) || !ChordHeld(binding.Shortcut, exact: true)) continue;
            int count = System.Numerics.BitOperations.PopCount((uint)binding.Shortcut.Mods);
            if (count > bestCount) { best = binding; bestCount = count; }
        }
        if (best is null) { Disarm(); return; }
        if (armed == best) return;
        armed = best;
        hold.Stop();
        hold.Start();
    }

    private void Disarm()
    {
        armed = null;
        hold.Stop();
    }

    internal void FireHoldForTest() => Fire();

    private void Fire()
    {
        hold.Stop();
        if (armed is not { } binding || active is not null || capturing) { armed = null; return; }
        armed = null;
        Prune();
        if (!ChordHeld(binding.Shortcut, exact: true)) return;
        // Pressing a key while Win or Alt is held stops Windows from opening Start or a menu bar on release.
        suppressMenu();
        Start(binding);
    }

    private nint Mouse(int code, nint message, nint pointer)
    {
        if (code < 0) return Native.CallNextHookEx(0, code, message, pointer);
        int button = 0;
        bool down = false;
        var data = Marshal.PtrToStructure<Native.MouseHookData>(pointer);
        if ((data.Flags & 1) != 0) return Native.CallNextHookEx(0, code, message, pointer);
        if (message is 0x20B or 0x20C) { button = (int)(data.MouseData >> 16); down = message == 0x20B; }
        else if (message is 0x207 or 0x208) { button = Shortcut.MouseMiddle; down = message == 0x207; }
        if (button is < 1 or > 3) return Native.CallNextHookEx(0, code, message, pointer);
        if (!down && swallowMouseUp == button) { swallowMouseUp = 0; return 1; }
        if (capturing)
        {
            if (!down) return 1;
            swallowMouseUp = button;
            FinishCapture(new Shortcut(Mods.None, 0, button));
            return 1;
        }
        if (down && active is null)
        {
            foreach (var binding in Bindings)
            {
                if (binding.Shortcut.Mouse != button || !Allowed(binding.Action)) continue;
                activeMouse = button;
                Start(binding);
                return 1;
            }
        }
        else if (!down && active is not null && activeMouse == button)
        {
            activeMouse = 0;
            Stop();
            return 1;
        }
        return Native.CallNextHookEx(0, code, message, pointer);
    }

    private void Start((VoiceAction Action, Shortcut Shortcut) binding)
    {
        active = binding;
        Pressed?.Invoke(binding.Action, foreground());
    }

    private void Stop()
    {
        if (active is not { } current) return;
        active = null;
        activeKey = activeMouse = 0;
        Released?.Invoke(current.Action);
    }

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        hold.Dispose();
        captureTimeout.Dispose();
        if (keyboard != 0) Native.UnhookWindowsHookEx(keyboard);
        if (mouse != 0) Native.UnhookWindowsHookEx(mouse);
    }
}
