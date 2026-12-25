using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace SendCopy.App.Views;

/// Green when something is online, gray otherwise.
public sealed partial class OnlineDot : UserControl
{
    public static readonly DependencyProperty IsOnlineProperty = DependencyProperty.Register(nameof(IsOnline), typeof(bool), typeof(OnlineDot), new(false));

    public OnlineDot() => InitializeComponent();

    public bool IsOnline
    {
        get => (bool)GetValue(IsOnlineProperty);
        set => SetValue(IsOnlineProperty, value);
    }
}
