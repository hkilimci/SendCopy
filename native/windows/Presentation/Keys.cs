namespace SendCopy.Presentation;

/// The values are those of the Windows hotkey API.
[Flags]
public enum KeyModifiers { None = 0, Alt = 1, Control = 2, Shift = 4, Windows = 8 }

/// The global shortcut that opens the panel. `Key` is a Windows virtual key code.
public sealed record Shortcut(KeyModifiers Modifiers, int Key)
{
    /// A shortcut takes its keys away from every other app, so it must not cover typing or common commands such as Ctrl+V.
    public bool IsUsable
    {
        get
        {
            if (IsModifier(Key)) return false;
            if (Key is >= 0x70 and <= 0x87 || Modifiers.HasFlag(KeyModifiers.Windows)) return true;
            var strong = Modifiers & (KeyModifiers.Control | KeyModifiers.Alt);
            if (strong == KeyModifiers.None) return false;
            // Ctrl or Alt alone only with punctuation, such as Ctrl+".
            return System.Numerics.BitOperations.PopCount((uint)Modifiers) > 1 || Key is >= 0xBA and <= 0xE2;
        }
    }

    /// Shift, Ctrl, Alt and the Windows keys, which people press first.
    public static bool IsModifier(int key) => key is 0x10 or 0x11 or 0x12 or 0x5B or 0x5C or (>= 0xA0 and <= 0xA5);
}

public enum PanelAction { Up, Down, Paste, PastePlain, Copy, Preview, Close, Delete, PasteSlot }

/// Keyboard commands of the panel. The search field keeps the focus, so the panel looks at each key first.
public readonly record struct PanelKey(PanelAction Action, int Slot = 0)
{
    /// Null when the key belongs to the search field.
    public static PanelKey? From(int key, KeyModifiers modifiers) => (key, modifiers) switch
    {
        (0x26, KeyModifiers.None) => new(PanelAction.Up),
        (0x28, KeyModifiers.None) => new(PanelAction.Down),
        (0x0D, KeyModifiers.None) => new(PanelAction.Paste),
        (0x0D, KeyModifiers.Shift) => new(PanelAction.PastePlain),
        (0x0D, KeyModifiers.Control) => new(PanelAction.Copy),
        (0x09, KeyModifiers.None) => new(PanelAction.Preview),
        (0x1B, KeyModifiers.None) => new(PanelAction.Close),
        (0x2E, KeyModifiers.None) => new(PanelAction.Delete),
        (>= 0x31 and <= 0x39, KeyModifiers.Control) => new(PanelAction.PasteSlot, key - 0x31),
        (>= 0x61 and <= 0x69, KeyModifiers.Control) => new(PanelAction.PasteSlot, key - 0x61),
        _ => null,
    };
}
