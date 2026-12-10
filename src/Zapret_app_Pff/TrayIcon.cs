using System.Drawing;
using System.Runtime.InteropServices;
using System.Windows.Interop;
using System.Windows.Threading;
using Forms = System.Windows.Forms;

namespace ZapretAppPff;

internal sealed class TrayIcon : IDisposable
{
    private static readonly Guid IconId = new("8818CF29-11F3-47D9-90F2-EE0EA2C91357");
    private static readonly uint TaskbarCreated = RegisterWindowMessage("TaskbarCreated");
    private const int CallbackMessage = 0x8001;
    private const int Add = 0, Modify = 1, Delete = 2;
    private const uint MessageFlag = 1, IconFlag = 2, TipFlag = 4, GuidFlag = 0x20;
    private const int LeftButtonUp = 0x0202, RightButtonUp = 0x0205;

    private readonly HwndSource _window;
    private readonly DispatcherTimer _timer;
    private readonly Forms.ContextMenuStrip _menu;
    private readonly Icon _icon;
    private string _text = WindowsTools.ProductName;
    private nint _taskbar;
    private bool _registered;

    public TrayIcon(Icon icon, Forms.ContextMenuStrip menu)
    {
        _icon = icon;
        _menu = menu;
        _window = new HwndSource(new HwndSourceParameters("Zapret_app_Pff.Tray")
        {
            WindowStyle = unchecked((int)0x80000000), // Hidden top-level window for shell notifications.
            ExtendedWindowStyle = 0x80,
            Width = 0,
            Height = 0
        });
        _timer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(2) };
        _timer.Tick += (_, _) => EnsureRegistered();
        _window.AddHook(WindowMessage);
        EnsureRegistered();
        _timer.Start();
    }

    public event Action? Activated;

    public string Text
    {
        set
        {
            if (_text == value)
                return;
            _text = value;
            if (!_registered)
                return;
            var data = Data();
            if (!Shell_NotifyIcon(Modify, ref data))
            {
                _registered = false;
                _timer.Interval = TimeSpan.FromSeconds(2);
            }
        }
    }

    public bool EnsureRegistered()
    {
        var taskbar = FindWindow("Shell_TrayWnd", null);
        var data = Data();
        if (_registered && taskbar == _taskbar && Shell_NotifyIcon(Modify, ref data))
            return true;

        _taskbar = taskbar;
        _registered = taskbar != 0 && Shell_NotifyIcon(Add, ref data);
        _timer.Interval = TimeSpan.FromSeconds(_registered ? 15 : 2);
        return _registered;
    }

    private nint WindowMessage(nint hwnd, int message, nint wParam, nint lParam, ref bool handled)
    {
        if (message == TaskbarCreated)
        {
            _registered = false;
            EnsureRegistered();
        }
        else if (message == CallbackMessage)
        {
            var action = (int)lParam & 0xFFFF;
            if (action == LeftButtonUp)
                Activated?.Invoke();
            else if (action == RightButtonUp)
            {
                SetForegroundWindow(hwnd);
                _menu.Show(Forms.Cursor.Position);
            }
            handled = true;
        }
        return 0;
    }

    private NotificationData Data() => new()
    {
        Size = (uint)Marshal.SizeOf<NotificationData>(),
        Window = _window.Handle,
        Id = 1,
        Flags = MessageFlag | IconFlag | TipFlag | GuidFlag,
        Callback = CallbackMessage,
        Icon = _icon.Handle,
        Tip = _text,
        Info = "",
        InfoTitle = "",
        Guid = IconId
    };

    public void Dispose()
    {
        _timer.Stop();
        _window.RemoveHook(WindowMessage);
        var data = Data();
        Shell_NotifyIcon(Delete, ref data);
        _window.Dispose();
        _menu.Dispose();
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct NotificationData
    {
        public uint Size;
        public nint Window;
        public uint Id;
        public uint Flags;
        public uint Callback;
        public nint Icon;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string Tip;
        public uint State;
        public uint StateMask;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)] public string Info;
        public uint Version;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] public string InfoTitle;
        public uint InfoFlags;
        public Guid Guid;
        public nint BalloonIcon;
    }

    [DllImport("shell32.dll", EntryPoint = "Shell_NotifyIconW")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool Shell_NotifyIcon(int message, ref NotificationData data);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern uint RegisterWindowMessage(string message);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern nint FindWindow(string className, string? windowName);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetForegroundWindow(nint window);
}
