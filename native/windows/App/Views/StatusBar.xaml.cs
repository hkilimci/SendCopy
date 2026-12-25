using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using SendCopy.Presentation;

namespace SendCopy.App.Views;

/// The transfer that matters most now, what the app is doing, and problems. Hidden while there is nothing of that.
public sealed partial class StatusBar : UserControl
{
    public StatusBar() => InitializeComponent();

    public AppModel Model => App.Model;

    private void OnCloseNotice(object sender, RoutedEventArgs e) => Model.Activity.CloseNotice();
}
