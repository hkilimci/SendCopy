using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using SendCopy.Presentation;

namespace SendCopy.App.Views;

/// Offers to save the devices of the last one-time codes.
public sealed partial class ContactCards : UserControl
{
    public ContactCards() => InitializeComponent();

    public AppModel Model => App.Model;

    private static ContactRow RowOf(object button) => (ContactRow)((Button)button).Tag;

    private void OnSave(object sender, RoutedEventArgs e) => _ = Model.Known.SaveAsync(RowOf(sender));
    private void OnDismiss(object sender, RoutedEventArgs e) => Model.Known.Dismiss(RowOf(sender));
}
