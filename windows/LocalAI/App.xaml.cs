using System;
using System.Windows;

namespace LocalAI;

public partial class App : Application
{
    private readonly string[] _startupArgs;
    private AppController? _controller;

    public App() : this(Array.Empty<string>())
    {
    }

    public App(string[] startupArgs)
    {
        _startupArgs = startupArgs;
        InitializeComponent();
    }

    protected override void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);
        _controller = new AppController(this);
        _controller.Start(_startupArgs);
    }

    protected override void OnExit(ExitEventArgs e)
    {
        _controller?.Dispose();
        _controller = null;
        base.OnExit(e);
    }
}
