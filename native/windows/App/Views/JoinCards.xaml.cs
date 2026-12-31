using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using SendCopy.Presentation;

namespace SendCopy.App.Views;

/// Devices that ask to join the group.
public sealed partial class JoinCards : UserControl
{
    public JoinCards() => InitializeComponent();

    public AppModel Model => App.Model;

    private static JoinRow RowOf(object button) => (JoinRow)((Button)button).Tag;

    private void OnOpen(object sender, RoutedEventArgs e)
    {
        _ = Model.Devices.OpenAsync(RowOf(sender));
        // The panel closes as soon as the user looks at the other device, so the number is typed in the main window.
        App.ShowMain(Section.Devices);
    }

    private void OnDecline(object sender, RoutedEventArgs e) => _ = Model.Devices.DeclineAsync(RowOf(sender));
}
