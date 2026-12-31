using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using SendCopy.Presentation;

namespace SendCopy.App.Views;

/// Asks what to do when the keys of this device are lost.
public sealed partial class DamagedCard : UserControl
{
    public DamagedCard() => InitializeComponent();

    public AppModel Model => App.Model;

    private void OnStartAgain(object sender, RoutedEventArgs e) => _ = Model.Devices.StartAgainAsync();
    private void OnCancel(object sender, RoutedEventArgs e) => _ = Model.Devices.StayOfflineAsync();
}
