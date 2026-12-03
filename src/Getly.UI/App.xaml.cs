using Microsoft.UI.Xaml;

namespace Getly.UI;

public partial class App : Application
{
    private Views.MainWindow? _window;

    public App()
    {
        InitializeComponent();
    }

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        _window = new Views.MainWindow();
        Program.StartActivationListener(() => _window?.RestoreAndActivate());
        _window.Activate();
    }
}
