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

    private void OnAccept(object sender, RoutedEventArgs e) => _ = Model.Devices.AnswerAsync(RowOf(sender), accept: true);
    private void OnDecline(object sender, RoutedEventArgs e) => _ = Model.Devices.AnswerAsync(RowOf(sender), accept: false);
}
