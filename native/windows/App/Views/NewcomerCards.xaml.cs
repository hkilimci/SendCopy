using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using SendCopy.Presentation;

namespace SendCopy.App.Views;

/// Devices that have just come into the group. The user can take back what this PC did.
public sealed partial class NewcomerCards : UserControl
{
    public NewcomerCards() => InitializeComponent();

    public AppModel Model => App.Model;

    private static NewcomerRow RowOf(object button) => (NewcomerRow)((Button)button).Tag;

    private void OnUndo(object sender, RoutedEventArgs e) => _ = Model.Devices.UndoAsync(RowOf(sender));
    private void OnSeen(object sender, RoutedEventArgs e) => Model.Devices.Dismiss(RowOf(sender));
}
