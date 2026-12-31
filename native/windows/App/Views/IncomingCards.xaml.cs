using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using SendCopy.Presentation;

namespace SendCopy.App.Views;

/// Content from other devices that waits for the user's answer.
public sealed partial class IncomingCards : UserControl
{
    public IncomingCards() => InitializeComponent();

    public AppModel Model => App.Model;

    private static OfferRow RowOf(object button) => (OfferRow)((Button)button).Tag;
    private static TextRow TextOf(object button) => (TextRow)((Button)button).Tag;

    private void OnReceive(object sender, RoutedEventArgs e) => Model.Transfers.Accept(RowOf(sender));
    private void OnReceiveAll(object sender, RoutedEventArgs e) => Model.Transfers.Accept(RowOf(sender), all: true);
    private void OnDecline(object sender, RoutedEventArgs e) => _ = Model.Transfers.RejectAsync(RowOf(sender));
    private void OnAcceptText(object sender, RoutedEventArgs e) => _ = Model.Transfers.AnswerTextAsync(TextOf(sender), accept: true);
    private void OnDeclineText(object sender, RoutedEventArgs e) => _ = Model.Transfers.AnswerTextAsync(TextOf(sender), accept: false);
}
