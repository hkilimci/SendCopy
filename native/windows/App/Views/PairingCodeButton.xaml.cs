using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using SendCopy.Presentation;

namespace SendCopy.App.Views;

/// Shows the pairing code of the group: as a QR code for a phone, and as words for a computer.
/// The words cannot be selected, because a normal copy of them would enter the history.
public sealed partial class PairingCodeButton : UserControl
{
    public PairingCodeButton() => InitializeComponent();

    public AppModel Model => App.Model;

    private void OnOpening(object? sender, object e) => CopyButton.Content = "Copy";
    private void OnDone(object sender, RoutedEventArgs e) => CodeFlyout.Hide();

    private async void OnCopy(object sender, RoutedEventArgs e)
    {
        if (await Model.CopyPairingCodeAsync()) CopyButton.Content = "Copied";
    }
}
