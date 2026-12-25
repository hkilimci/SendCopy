namespace SendCopy.Presentation;

/// The global shortcut of the operating system.
public interface IHotkeys
{
    /// The shortcut for the keyboard layout of this PC.
    Shortcut Standard { get; }
    /// Replaces the current shortcut. False when another app uses it.
    bool Activate(Shortcut shortcut);
    void Deactivate();
    string Describe(Shortcut shortcut);
    /// Whether the keys type a character such as @ on this keyboard layout.
    bool TypesCharacter(Shortcut shortcut);
}

/// Shows and changes the shortcut that opens the panel.
public sealed class ShortcutModel : Observable
{
    private const int Escape = 0x1B;
    private readonly IHotkeys _keys;
    private readonly AppModel _app;
    private bool _isRecording, _isActive;

    public ShortcutModel(IHotkeys keys, AppModel app)
    {
        (_keys, _app) = (keys, app);
        _isActive = keys.Activate(Current);
    }

    public Shortcut Current => _app.Settings.Shortcut ?? _keys.Standard;
    public string Text => _keys.Describe(Current);
    public string ButtonText => IsRecording ? "Press keys…" : Text;
    /// False when another app uses the shortcut.
    public bool IsActive { get => _isActive; private set => Set(ref _isActive, value); }
    public bool IsRecording { get => _isRecording; private set => Set(ref _isRecording, value); }
    public bool CanReset => !IsRecording && _app.Settings.Shortcut is not null;
    public string Help => IsRecording ? "Use Ctrl or Alt with one more modifier key, the Windows key, or a function key. Press Esc to cancel."
        : IsActive ? "Opens the quick paste panel in every app."
        : "Another app uses this shortcut. Choose another one.";

    /// Starts to wait for new keys, or stops it. The current shortcut is free meanwhile, so that it can be pressed again.
    public void Record(bool on)
    {
        if (on == IsRecording) return;
        IsRecording = on;
        if (on) _keys.Deactivate();
        else IsActive = _keys.Activate(Current);
        ShowChange();
    }

    /// The user pressed these keys while this waits.
    public void Press(int key, KeyModifiers modifiers)
    {
        if (!IsRecording || Shortcut.IsModifier(key)) return;
        if (key == Escape && modifiers == KeyModifiers.None)
        {
            Record(false);
            return;
        }
        var shortcut = new Shortcut(modifiers, key);
        var name = _keys.Describe(shortcut);
        if (!shortcut.IsUsable) _app.Activity.Note($"{name} cannot be used, because other apps need it.");
        else if (_keys.TypesCharacter(shortcut)) _app.Activity.Note($"{name} cannot be used, because it types a character.");
        else if (!_keys.Activate(shortcut)) _app.Activity.Note($"{name} is already in use.");
        else
        {
            _app.ChangeSettings(s => s with { Shortcut = shortcut });
            Record(false);
        }
    }

    public void Reset()
    {
        _app.ChangeSettings(s => s with { Shortcut = null });
        IsActive = _keys.Activate(Current);
        ShowChange();
    }

    private void ShowChange()
    {
        foreach (var name in new[] { nameof(Current), nameof(Text), nameof(ButtonText), nameof(CanReset), nameof(Help) }) Raise(name);
    }
}
