using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using SendCopy.Presentation;

namespace SendCopy.App.Views;

/// The actions that fit the state of one transfer.
public sealed partial class TransferButtons : UserControl
{
    public static readonly DependencyProperty RowProperty = DependencyProperty.Register(nameof(Row), typeof(TransferRow), typeof(TransferButtons), new(null));

    public TransferButtons() => InitializeComponent();

    public TransferRow? Row
    {
        get => (TransferRow?)GetValue(RowProperty);
        set => SetValue(RowProperty, value);
    }

    private void OnCancel(object sender, RoutedEventArgs e)
    {
        if (Row is { } row) App.Model.Transfers.Cancel(row);
    }

    private void OnRetry(object sender, RoutedEventArgs e)
    {
        if (Row is { } row) App.Model.Transfers.Retry(row);
    }

    private async void OnDiscard(object sender, RoutedEventArgs e)
    {
        if (Row is { } row && await Look.ConfirmAsync(this, "Discard this transfer?", row.DiscardText, "Discard")) App.Model.Transfers.Discard(row);
    }
}
