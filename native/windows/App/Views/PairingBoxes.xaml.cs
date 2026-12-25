using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using SendCopy.Presentation;
using Windows.System;

namespace SendCopy.App.Views;

/// Four boxes for the words of a pairing code. Together they behave like one text field.
public sealed partial class PairingBoxes : UserControl
{
    private readonly TextBox[] _boxes;

    public PairingBoxes()
    {
        InitializeComponent();
        _boxes = [First, Second, Third, Fourth];
        Devices.PropertyChanged += (_, e) =>
        {
            if (e.PropertyName == nameof(DevicesModel.Words)) ShowWords();
        };
        ShowWords();
    }

    private static DevicesModel Devices => App.Model.Devices;

    private void ShowWords()
    {
        foreach (var (box, word) in _boxes.Zip(Devices.Words.Words))
        {
            if (box.Text == word) continue;
            // A new text moves the cursor to the start.
            var cursor = box.SelectionStart;
            box.Text = word;
            box.SelectionStart = Math.Min(cursor, word.Length);
        }
    }

    private void OnTyped(object sender, TextChangedEventArgs e) => Take(Array.IndexOf(_boxes, (TextBox)sender));

    /// Gives the text of a box to the model, which can move words into other boxes.
    private void Take(int index)
    {
        // The model itself changed the text.
        if (_boxes[index].Text == Devices.Words.Words[index]) return;
        if (Devices.TypeWord(index, _boxes[index].Text) is { } next) Edit(next);
    }

    private void Edit(int index)
    {
        _boxes[index].Focus(FocusState.Programmatic);
        _boxes[index].SelectionStart = _boxes[index].Text.Length;
    }

    private void OnKey(object sender, KeyRoutedEventArgs e)
    {
        var index = Array.IndexOf(_boxes, e.OriginalSource as TextBox);
        if (index < 0) return;
        if (e.Key == VirtualKey.Back && index > 0 && _boxes[index].Text.Length == 0)
        {
            e.Handled = true;
            Edit(index - 1);
        }
        else if (e.Key == VirtualKey.Enter)
        {
            e.Handled = true;
            // The event for the last letter can come after the key.
            Take(index);
            if (Devices.CanJoin) _ = Devices.JoinGroupAsync();
            else Edit(Devices.Words.Words.IndexOf(""));
        }
    }
}
