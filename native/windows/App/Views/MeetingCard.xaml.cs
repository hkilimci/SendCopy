using System.ComponentModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using SendCopy.Presentation;
using Windows.System;

namespace SendCopy.App.Views;

/// What the user has to do while this PC meets another device.
public sealed partial class MeetingCard : UserControl
{
    public static readonly DependencyProperty MeetingProperty = DependencyProperty.Register(nameof(Meeting), typeof(MeetingModel), typeof(MeetingCard), new(null));

    public MeetingCard()
    {
        InitializeComponent();
        Loaded += (_, _) =>
        {
            if (Meeting is { } meeting) meeting.PropertyChanged += OnChanged;
        };
        Unloaded += (_, _) =>
        {
            if (Meeting is { } meeting) meeting.PropertyChanged -= OnChanged;
        };
    }

    public MeetingModel? Meeting
    {
        get => (MeetingModel?)GetValue(MeetingProperty);
        set => SetValue(MeetingProperty, value);
    }

    private void OnChanged(object? sender, PropertyChangedEventArgs e)
    {
        // The box is not visible yet at this moment.
        if (e.PropertyName == nameof(MeetingModel.AsksNumber) && Meeting is { AsksNumber: true }) DispatcherQueue.TryEnqueue(() => DigitsBox.Focus(FocusState.Programmatic));
    }

    private void OnKey(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key != VirtualKey.Enter) return;
        e.Handled = true;
        _ = Meeting?.ContinueAsync();
    }

    private void OnContinue(object sender, RoutedEventArgs e) => _ = Meeting?.ContinueAsync();
    private void OnYes(object sender, RoutedEventArgs e) => _ = Meeting?.ConfirmAsync();
    private void OnCancel(object sender, RoutedEventArgs e) => _ = Meeting?.CancelAsync();
}
