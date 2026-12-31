using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using SendCopy.Presentation;

namespace SendCopy.App.Views;

/// Lets a device into the group: with a QR code for a phone, and with words for a computer.
/// The words cannot be selected, because a normal copy of them would enter the history.
public sealed partial class GroupCodeView : UserControl
{
    public GroupCodeView() => InitializeComponent();

    public AppModel Model => App.Model;

    private async void OnCopy(object sender, RoutedEventArgs e)
    {
        if (await Model.CopyWordsAsync()) CopyButton.Content = "Copied";
    }
}
