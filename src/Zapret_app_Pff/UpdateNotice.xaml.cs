using System.Windows;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Animation;

namespace ZapretAppPff;

public partial class UpdateNotice : Window
{
    private readonly Func<Task>? _update;
    private bool _dismissing;
    private bool _updating;

    public UpdateNotice(string title, string message, Func<Task>? update)
    {
        InitializeComponent();
        _update = update;
        Title = title;
        Heading.Text = title;
        Message.Text = message;
        Actions.Visibility = update is null ? Visibility.Collapsed : Visibility.Visible;

        Loaded += (_, _) =>
        {
            Animate(opacity: 1, offset: 0, milliseconds: 220);
        };
    }

    private async void UpdateClick(object sender, RoutedEventArgs e)
    {
        if (_dismissing || _updating || _update is null)
            return;

        _updating = true;
        InstallButton.IsEnabled = false;
        try { await _update(); }
        finally
        {
            _updating = false;
            InstallButton.IsEnabled = true;
        }
    }

    public double Place(double bottom)
    {
        var area = SystemParameters.WorkArea;
        Left = Math.Max(area.Left, area.Right - ActualWidth - 12);
        Top = Math.Max(area.Top, bottom - ActualHeight);
        return Top - 8;
    }

    private void DismissClick(object sender, RoutedEventArgs e) => Dismiss();

    protected override void OnPreviewKeyDown(KeyEventArgs e)
    {
        base.OnPreviewKeyDown(e);
        if (e.Key == Key.Escape)
        {
            Dismiss();
            e.Handled = true;
        }
    }

    private void Dismiss()
    {
        if (_dismissing)
            return;

        _dismissing = true;
        IsHitTestVisible = false;
        Animate(opacity: 0, offset: 10, milliseconds: 180, completed: Close);
    }

    private void Animate(double opacity, double offset, int milliseconds, Action? completed = null)
    {
        var duration = TimeSpan.FromMilliseconds(milliseconds);
        var fade = new DoubleAnimation(opacity, new Duration(duration));
        if (completed is not null)
            fade.Completed += (_, _) => completed();

        Slide.BeginAnimation(TranslateTransform.YProperty, new DoubleAnimation(offset, new Duration(duration))
        {
            EasingFunction = new CubicEase { EasingMode = EasingMode.EaseOut }
        });
        BeginAnimation(OpacityProperty, fade);
    }

    protected override void OnClosed(EventArgs e)
    {
        BeginAnimation(OpacityProperty, null);
        base.OnClosed(e);
    }
}
