using SendCopy.Presentation;
using Windows.Win32;
using Windows.Win32.UI.Input.KeyboardAndMouse;

namespace SendCopy.Platform;

/// The global shortcut. Windows gives each one to a single app.
public sealed class Hotkey : IHotkeys, IDisposable
{
    private const int Id = 1;
    private readonly MessageWindow _window;
    private bool _isActive;

    public Hotkey(MessageWindow window)
    {
        _window = window;
        window.Received += OnMessage;
    }

    public event Action? Pressed;

    public Shortcut Standard => Keyboard.StandardShortcut;
    public string Describe(Shortcut shortcut) => Keyboard.Describe(shortcut);
    public bool TypesCharacter(Shortcut shortcut) => Keyboard.TypesCharacter(shortcut);

    public bool Activate(Shortcut shortcut)
    {
        Deactivate();
        return _isActive = PInvoke.RegisterHotKey(_window.Handle, Id, (HOT_KEY_MODIFIERS)shortcut.Modifiers | HOT_KEY_MODIFIERS.MOD_NOREPEAT, (uint)shortcut.Key);
    }

    public void Deactivate()
    {
        if (_isActive) PInvoke.UnregisterHotKey(_window.Handle, Id);
        _isActive = false;
    }

    public void Dispose()
    {
        _window.Received -= OnMessage;
        Deactivate();
    }

    private void OnMessage(uint message, nuint wParam, nint lParam)
    {
        if (message == PInvoke.WM_HOTKEY && _isActive) Pressed?.Invoke();
    }
}

/// Reads the active keyboard layout. The same character has another key on each layout.
public static class Keyboard
{
    private const uint KeyToCharacter = 2;
    private static readonly Dictionary<int, string> Names = new()
    {
        [0x08] = "Backspace", [0x09] = "Tab", [0x0D] = "Enter", [0x1B] = "Esc", [0x20] = "Space", [0x21] = "Page Up", [0x22] = "Page Down",
        [0x23] = "End", [0x24] = "Home", [0x25] = "Left", [0x26] = "Up", [0x27] = "Right", [0x28] = "Down", [0x2D] = "Insert", [0x2E] = "Delete",
    };

    /// Ctrl and the key that types a double quote, as on the Mac. Shift is added on layouts that need it for the quote.
    public static Shortcut StandardShortcut
    {
        get
        {
            var found = PInvoke.VkKeyScanEx('"', PInvoke.GetKeyboardLayout(0));
            var (key, shift) = (found & 0xFF, found >> 8);
            return shift switch
            {
                0 => new(KeyModifiers.Control, key),
                1 => new(KeyModifiers.Control | KeyModifiers.Shift, key),
                // The layout has no such key, or it needs AltGr.
                _ => new(KeyModifiers.Control | KeyModifiers.Shift, (int)VIRTUAL_KEY.VK_OEM_7),
            };
        }
    }

    /// The modifier keys that are down now.
    public static KeyModifiers Modifiers
    {
        get
        {
            static KeyModifiers If(VIRTUAL_KEY key, KeyModifiers modifier) => PInvoke.GetKeyState((int)key) < 0 ? modifier : KeyModifiers.None;
            return If(VIRTUAL_KEY.VK_CONTROL, KeyModifiers.Control) | If(VIRTUAL_KEY.VK_MENU, KeyModifiers.Alt) | If(VIRTUAL_KEY.VK_SHIFT, KeyModifiers.Shift)
                | If(VIRTUAL_KEY.VK_LWIN, KeyModifiers.Windows) | If(VIRTUAL_KEY.VK_RWIN, KeyModifiers.Windows);
        }
    }

    /// For example "Ctrl+Shift+V".
    public static string Describe(Shortcut shortcut)
    {
        var modifiers = new[] { (KeyModifiers.Windows, "Win+"), (KeyModifiers.Control, "Ctrl+"), (KeyModifiers.Alt, "Alt+"), (KeyModifiers.Shift, "Shift+") };
        return string.Concat(modifiers.Where(m => shortcut.Modifiers.HasFlag(m.Item1)).Select(m => m.Item2)) + NameOf(shortcut.Key);
    }

    /// Ctrl+Alt is the same as AltGr. On many layouts it types characters such as @ or €, and a shortcut would block them.
    public static unsafe bool TypesCharacter(Shortcut shortcut)
    {
        if (!shortcut.Modifiers.HasFlag(KeyModifiers.Control | KeyModifiers.Alt)) return false;
        var state = stackalloc byte[256];
        state[(int)VIRTUAL_KEY.VK_CONTROL] = state[(int)VIRTUAL_KEY.VK_MENU] = 0x80;
        if (shortcut.Modifiers.HasFlag(KeyModifiers.Shift)) state[(int)VIRTUAL_KEY.VK_SHIFT] = 0x80;
        var text = stackalloc char[8];
        const uint keepKeyboardState = 1 << 2;
        var length = PInvoke.ToUnicodeEx((uint)shortcut.Key, 0, state, text, 8, keepKeyboardState, PInvoke.GetKeyboardLayout(0));
        // Negative for an accent that waits for the next key.
        return length < 0 || (length > 0 && !char.IsControl(text[0]));
    }

    private static string NameOf(int key)
    {
        if (key is >= 0x70 and <= 0x87) return $"F{key - 0x6F}";
        if (Names.TryGetValue(key, out var name)) return name;
        // The high bit marks an accent key.
        var character = (char)(PInvoke.MapVirtualKeyEx((uint)key, (MAP_VIRTUAL_KEY_TYPE)KeyToCharacter, PInvoke.GetKeyboardLayout(0)) & 0xFFFF);
        return character > ' ' ? char.ToUpper(character).ToString() : $"Key {key}";
    }
}
