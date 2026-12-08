using System.Reflection;
using System.Runtime.InteropServices;
using EarPair.App.Interop;
using EarPair.App.Services;
using EarPair.App.ViewModels;
using EarPair.Sender;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;

namespace EarPair.App;

/// <summary>
/// App：持有发送引擎、设置、Mac 发现和通知区域图标。通知区域图标是常驻入口；
/// 主窗口按需创建，关掉就销毁，EarPair 留在通知区域继续发送。
/// </summary>
public partial class App : Application
{
    public static readonly string Version =
        Assembly.GetExecutingAssembly().GetName().Version?.ToString(3) ?? "0.2.4";

    private readonly bool _startInBackground;
    private DispatcherQueue? _dispatcher;
    private MainWindow? _window;
    private TrayIcon? _tray;
    private bool _refreshQueued;
    private bool _postMuteDismissed;
    private bool _quitting;
#if DEBUG
    private readonly Demo.Scene? _demo;
    private readonly ElementTheme _demoTheme;
#endif

    public SenderEngine Engine { get; } = new();
    public AppSettings Settings { get; }
    public MacDiscovery Discovery { get; } = new();
    public Updater Updater { get; } = new(VersionText.Parse(Version) ?? new Version(0, 0, 0));
    private DispatcherQueueTimer? _updateTimer;
    private DispatcherQueueTimer? _followTimer;
    /// <summary>目标 Mac 联系不上以后试过的地址（联系上了就清空）</summary>
    private readonly HashSet<string> _triedAddresses = [];
    /// <summary>以下都是 Environment.TickCount64：上次换地址、开始联系不上、上次重新查找</summary>
    private long _addressChangedAt = long.MinValue / 2;
    private long _unreachableSince;
    private long _rediscoveredAt = long.MinValue / 2;
    /// <summary>换了地址以后先给它这么久（毫秒）回应，再判断要不要接着换</summary>
    private const long AddressGrace = 6_000;
    /// <summary>
    /// 联系不上这么久（毫秒）、能试的地址都试过了，就让 Bonjour 重新查一遍。之后间隔从 30 秒起每次加倍，最长 5 分钟
    /// （Mac 睡着了的话不用一直查）；联系上了就重新从 30 秒算
    /// </summary>
    private const long RediscoverAfter = 10_000;
    private const long RediscoverFirst = 30_000;
    private const long RediscoverLongest = 300_000;
    private long _rediscoverEvery = RediscoverFirst;
    /// <summary>关掉的更新提示（状态 + 版本）：这次运行里同样的提示不再显示</summary>
    private string? _updateBarDismissed;

    /// <summary>界面上的发送开关</summary>
    public bool SwitchOn { get; private set; }

    /// <summary>引擎状态、设置或发现列表变了（在界面线程上）</summary>
    public event Action? StateChanged;

    /// <summary>系统的输出设备有增减（在界面线程上）</summary>
    public event Action? DevicesChanged;

    public static new App Current => (App)Application.Current;

    public App(bool startInBackground, string? demo = null, string? theme = null)
    {
        _startInBackground = startInBackground;
        Settings = AppSettings.Load();
#if DEBUG
        if (demo is not null && Demo.Create(demo) is { } scene)
        {
            _demo = scene;
            _demoTheme = theme == "dark" ? ElementTheme.Dark : theme == "light" ? ElementTheme.Light : ElementTheme.Default;
            Settings = new AppSettings { ReadOnly = true, Target = scene.Target, SenderId = "demo" };
            SwitchOn = scene.SwitchOn;
            AppLog.Enabled = false;
        }
#endif
        InitializeComponent();
        // 关掉窗口不退出：EarPair 留在通知区域，只有“退出”才真正结束
        DispatcherShutdownMode = DispatcherShutdownMode.OnExplicitShutdown;
        // 没接住的异常记进日志（含 HRESULT 和调用栈），方便事后排查
        UnhandledException += (_, e) => AppLog.Write(Strings.LogUnhandled(e.Exception.HResult, e.Exception));
        AppDomain.CurrentDomain.UnhandledException += (_, e) => AppLog.Write(Strings.LogUnhandledBackground(e.ExceptionObject));
    }

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        _dispatcher = DispatcherQueue.GetForCurrentThread();
#if DEBUG
        if (_demo is not null)
        {
            Discovery.ShowDemo(Demo.Macs);
            ShowMainWindow();
            _window?.SetTheme(_demoTheme);
            return;
        }
#endif
        AppLog.Prune();
        string architecture = RuntimeInformation.ProcessArchitecture.ToString(), os = Environment.OSVersion.VersionString;
        AppLog.Write(_startInBackground ? Strings.LogStartingAtLogin(Version, architecture, os)
                                        : Strings.LogStarting(Version, architecture, os));

        // 上次异常退出时留下的本机静音：恢复
        if (Settings.MutedByUs is { } leftover)
        {
            // 设备现在不在（被拔掉了）：交给引擎，设备插回来时再恢复
            if (SenderEngine.RestoreLeftoverMute(leftover)) AppLog.Write(Strings.LogRestoredMute);
            else Engine.RestoreMuteWhenBack(leftover);
            Settings.MutedByUs = null;
            Settings.Save();
        }
        Autostart.FixPath();

        _tray = new TrayIcon(Path.Combine(AppContext.BaseDirectory, "Assets")) { MenuProvider = TrayMenu };
        _tray.Activated += ShowMainWindow;
        _tray.SessionEnding += OnSessionEnding;
        // 安装程序（覆盖安装、自动更新）要求关闭：处理完这条消息就退出（Quit 会停止发送、恢复本机声音）。
        // 不马上退出的话，安装程序要等到超时，看起来像卡住了
        _tray.CloseRequested += () =>
        {
            AppLog.Write(Strings.LogCloseRequested);
            _dispatcher.TryEnqueue(Quit);
        };

        Engine.Log += AppLog.Write;
        Engine.Changed += QueueRefresh;
        Engine.DevicesChanged += () => _dispatcher.TryEnqueue(() => DevicesChanged?.Invoke());
        Engine.MutedDeviceChanged += id => _dispatcher.TryEnqueue(() =>
        {
            Settings.MutedByUs = id;
            Settings.Save();
        });
        Engine.PostMuteDetected += id => _dispatcher.TryEnqueue(() =>
        {
            if (!Settings.PostMuteDevices.Contains(id)) Settings.PostMuteDevices.Add(id);
            _postMuteDismissed = false;
            Settings.Save();
            AppLog.Write(Strings.LogPostMuteDevice(id));
        });
        Engine.RemoteSeen += status => _dispatcher.TryEnqueue(() => OnRemoteSeen(status));
        Discovery.Changed += () => _dispatcher.TryEnqueue(OnDiscoveryChanged);
        Discovery.Start();
        // Mac 的地址变了不一定伴随 Bonjour 的变化（新地址可能早就报过了，只是当时旧地址还连得上）：定时再看一遍
        _followTimer = _dispatcher.CreateTimer();
        _followTimer.Interval = TimeSpan.FromSeconds(2);
        _followTimer.Tick += (_, _) => FollowTargetAddress();
        _followTimer.Start();

        // 启动 30 秒后检查一次更新（不和开机时的网络、发送抢），之后每 12 小时一次；自动检查关掉了就不查
        Updater.Log += AppLog.Write;
        Updater.Changed += () => _dispatcher.TryEnqueue(OnUpdaterChanged);
        _updateTimer = _dispatcher.CreateTimer();
        _updateTimer.Interval = TimeSpan.FromSeconds(30);
        _updateTimer.Tick += (timer, _) =>
        {
            // 运行中改 Interval，下一次还是按旧间隔触发（实测启动后 30 秒、60 秒各查了一次）：停下改好再开
            if (timer.Interval != TimeSpan.FromHours(12))
            {
                timer.Stop();
                timer.Interval = TimeSpan.FromHours(12);
                timer.Start();
            }
            if (UpdatePreference.AutoCheck) CheckForUpdates(manual: false);
        };
        _updateTimer.Start();

        // 上次退出时开关是开着的（比如开机自启）：继续发送
        if (Settings.Sending && Settings.Target is not null) StartSending();
        UpdateTray();

        if (!_startInBackground) ShowMainWindow();
    }

    // MARK: - 发送

    public void StartSending(bool ignoreSilence = false)
    {
        if (Settings.Target is not { } target) return;
        SwitchOn = true;
        Settings.Sending = true;
        Settings.Save();
        AppLog.Write(ignoreSilence ? Strings.LogStartSendingAnyway(target.Name, target.Host, target.Port)
                                   : Strings.LogStartSending(target.Name, target.Host, target.Port));
        Engine.Start(new SenderSettings(target.Host, target.Port, Settings.DeviceId)
        {
            MuteLocal = Settings.MuteLocal,
            UnmuteWhenRemoteMuted = Settings.UnmuteWhenRemoteMuted,
            PostMuteDevices = Settings.PostMuteDevices.ToHashSet(),
            SenderId = Settings.SenderId,
            SenderName = HostIdentity.Name,
            SenderKind = HostIdentity.Kind,
            App = Version,
            KnownToReply = target.KnownToReply,
            IgnoreSilence = ignoreSilence,
        });
        QueueRefresh();
    }

    public void StopSending()
    {
        SwitchOn = false;
        Settings.Sending = false;
        Settings.Save();
        AppLog.Write(Strings.LogStopSending);
        Engine.Stop();
        QueueRefresh();
    }

    /// <summary>选了一台 Mac：记住它，并开始发送</summary>
    public void SelectTarget(MacTarget target)
    {
        MacTarget? known = Settings.KnownMacs.FirstOrDefault(m => m.Matches(target));
        target.KnownToReply |= known?.KnownToReply == true;
        target.Kind ??= known?.Kind;
        Settings.Target = target;
        Settings.Remember(target);
        StartSending();
    }

    public void SelectDiscovered(DiscoveredMac mac) =>
        SelectTarget(new MacTarget { Id = mac.MacId, Name = mac.Name, Host = mac.Address, Port = mac.Port, Kind = mac.Kind });

    /// <summary>设置变了（设备、本机静音）：正在发送就按新设置重新开始</summary>
    public void ApplySettings()
    {
        Settings.Save();
        if (SwitchOn) StartSending();
        QueueRefresh();
    }

    public void DismissPostMuteNotice()
    {
        _postMuteDismissed = true;
        QueueRefresh();
    }

    public StatusView Status
    {
        get
        {
#if DEBUG
            if (_demo is { } scene)
                return StatusDescriber.Describe(scene.Snapshot, scene.SwitchOn, scene.Target, false, Demo.PcName, Demo.PcKind);
#endif
            return StatusDescriber.Describe(Engine.Snapshot, SwitchOn, Settings.Target, _postMuteDismissed);
        }
    }

    /// <summary>上次取过之后的峰值（0…1），界面用来算连线上光点的亮度</summary>
    public float TakePeak()
    {
#if DEBUG
        if (_demo is { } scene) return scene.Peak;
#endif
        (float left, float right) = Engine.TakePeaks();
        return Math.Max(left, right);
    }

    /// <summary>列表：记住的 Mac ∪ 正在看到的 Mac（看到的优先，用最新的地址）</summary>
    public IReadOnlyList<MacTarget> AvailableMacs()
    {
        var list = Discovery.Macs
            .Select(m => new MacTarget { Id = m.MacId, Name = m.Name, Host = m.Address, Port = m.Port, Kind = m.Kind })
            .ToList();
        foreach (MacTarget known in Settings.KnownMacs)
            if (!list.Any(m => m.Matches(known))) list.Add(known);
        if (Settings.Target is { } target && !list.Any(m => m.Matches(target))) list.Insert(0, target);
        return list;
    }

    /// <summary>菜单和按钮上 Mac 的名字：只写名字；两台重名时才在后面加 IP</summary>
    public static string MacTitle(MacTarget mac, IEnumerable<MacTarget> all)
    {
        static string NameOf(MacTarget m) => m.Name.Length > 0 ? m.Name : m.Host;
        string name = NameOf(mac);
        bool repeated = all.Any(m => NameOf(m) == name && !m.Matches(mac));
        return repeated ? Strings.NameWithAddress(name, mac.Host) : name;
    }

    private void OnRemoteSeen(StatusMessage status)
    {
        if (Settings.Target is not { } target) return;
        target.KnownToReply = true;
        if (string.IsNullOrEmpty(target.Id) && status.Id is { Length: > 0 }) target.Id = status.Id;
        if (status.Name is { Length: > 0 } name) target.Name = name;
        if (status.Kind is "laptop" or "desktop") target.Kind = status.Kind;
        Settings.Remember(target);
        Settings.Save();
        QueueRefresh();
    }

    private void OnDiscoveryChanged()
    {
        FollowTargetAddress();
        QueueRefresh();
    }

    /// <summary>
    /// 目标 Mac 的地址变了（DHCP 换了 IP、Mac 换了 Wi-Fi）时跟着换。没在发送时直接用 Bonjour 挑的地址；
    /// 发送时由 AddressFollower 决定：联系不上就换到 Bonjour 挑的或者它报过的其他地址，更好的地址出现了也换
    /// （比如之前连的是 Mac 在 ZeroTier 里的地址，现在找到了同一个局域网里的）。都试过了还不行，就让 Bonjour 重新查一遍
    /// </summary>
    private void FollowTargetAddress()
    {
        if (Settings.Target is not { Id: { Length: > 0 } id } target) return;
        DiscoveredMac? seen = Discovery.Macs.FirstOrDefault(m => m.MacId == id);
        long now = Environment.TickCount64;
        if (!SwitchOn)
        {
            _triedAddresses.Clear();
            if (seen is not null && System.Net.IPAddress.TryParse(target.Host, out _) &&
                (seen.Address != target.Host || seen.Port != target.Port))
                MoveTarget(target, seen, seen.Address, Strings.LogAddressChanged(target.Name, target.Host, seen.Address));
            return;
        }

        SenderSnapshot snapshot = Engine.Snapshot;
        bool unreachable = snapshot.Health != RemoteHealth.Busy &&
                           (snapshot.State is SenderState.WaitingForMac or SenderState.Failed ||
                            snapshot.Health == RemoteHealth.NoResponse);
        if (!unreachable)
        {
            _triedAddresses.Clear();
            _unreachableSince = 0;
            _rediscoverEvery = RediscoverFirst;
        }
        else if (_unreachableSince == 0)
        {
            _unreachableSince = now;
        }
        // 刚换过地址：先给它时间回应
        if (now - _addressChangedAt < AddressGrace) return;

        if (seen is not null)
        {
            if (unreachable) _triedAddresses.Add(target.Host);
            string? next = seen.Port != target.Port ? seen.Address
                : AddressFollower.Next(target.Host, seen.Address, seen.Addresses ?? [seen.Address], unreachable,
                                       _triedAddresses, AddressPicker.Current());
            if (next is not null)
            {
                string message = next == seen.Address
                    ? Strings.LogAddressChanged(target.Name, target.Host, next)
                    : Strings.LogTryAddress(target.Name, target.Host, next);
                MoveTarget(target, seen, next, message);
                _addressChangedAt = now;
                StartSending();
                return;
            }
        }

        if (unreachable && now - _unreachableSince > RediscoverAfter && now - _rediscoveredAt > _rediscoverEvery)
        {
            AppLog.Write(Strings.LogRediscover(target.Name.Length > 0 ? target.Name : target.Host));
            _rediscoveredAt = now;
            _rediscoverEvery = Math.Min(2 * _rediscoverEvery, RediscoverLongest);
            _triedAddresses.Clear();
            Discovery.Refresh();
        }
    }

    private void MoveTarget(MacTarget target, DiscoveredMac seen, string address, string message)
    {
        AppLog.Write(message);
        target.Host = address;
        target.Port = seen.Port;
        target.Kind = seen.Kind ?? target.Kind;
        Settings.Remember(target);
        Settings.Save();
        QueueRefresh();
    }

    /// <summary>关机或注销：同步停止发送、恢复本机声音（下次开机电脑不会一直没声音）</summary>
    private void OnSessionEnding()
    {
        AppLog.Write(Strings.LogSessionEnding);
        Engine.StopAndWait(TimeSpan.FromSeconds(2));
        // 静音的设备被拔掉了、没恢复成：留着记录，下次启动时恢复
        Settings.MutedByUs = Engine.PendingMuteRestore;
        Settings.Save();
    }

    // MARK: - 更新

    public void CheckForUpdates(bool manual)
    {
        if (manual) _updateBarDismissed = null;
        _ = Updater.CheckAsync(manual);
    }

    /// <summary>下载并安装新版本：安装程序启动后 EarPair 退出（先停发送、恢复本机声音），装完安装程序会重新打开它</summary>
    public async void InstallUpdate()
    {
        if (await Updater.DownloadAndInstallAsync()) Quit();
    }

    private string UpdateBarKey => $"{Updater.State}:{Updater.Latest?.Version}";

    /// <summary>更新提示条被关掉了：同一个状态、同一个版本这次运行不再显示</summary>
    public bool UpdateBarDismissed => _updateBarDismissed == UpdateBarKey;

    public void DismissUpdateBar()
    {
        _updateBarDismissed = UpdateBarKey;
        QueueRefresh();
    }

    private void OnUpdaterChanged()
    {
        // 发现新版本：每个版本用气泡提示一次（窗口关着时也能看到）
        if (Updater.State == UpdateState.Available && Updater.Latest is { } latest)
        {
            string version = latest.Version.ToString(3);
            if (Settings.NotifiedUpdate != version)
            {
                Settings.NotifiedUpdate = version;
                Settings.Save();
                _tray?.ShowBalloon(Strings.UpdateBalloonTitle, Strings.UpdateBalloonText(version));
            }
        }
        QueueRefresh();
    }

    // MARK: - 窗口

    public void ShowMainWindow()
    {
        if (_window is null)
        {
            _window = new MainWindow();
            _window.Closed += (_, _) => OnWindowClosed();
        }
        _window.ShowAndActivate();
    }

    /// <summary>第二次启动 EarPair 时（在其他线程上回调）把窗口叫出来。</summary>
    public void ShowMainWindowFromAnyThread() => _dispatcher?.TryEnqueue(ShowMainWindow);

    private void OnWindowClosed()
    {
        _window = null;
#if DEBUG
        if (_demo is not null)
        {
            Exit();
            return;
        }
#endif
        Settings.Save(); // 窗口大小
        if (!Settings.TrayHintShown)
        {
            Settings.TrayHintShown = true;
            Settings.Save();
            _tray?.ShowBalloon(Strings.BackgroundTitle, Strings.BackgroundText);
        }
    }

    public void Quit()
    {
        if (_quitting) return;
        _quitting = true;
        AppLog.Write(Strings.LogExit);
        Settings.Save();
        Discovery.Dispose();
        Engine.Dispose(); // 先停采集、恢复本机静音，再发 BYE
        Settings.MutedByUs = Engine.PendingMuteRestore;
        Settings.Save();
        _tray?.Dispose();
        _updateTimer?.Stop();
        _followTimer?.Stop();
        Updater.Dispose();
        _window?.Close();
        Exit();
    }

    // MARK: - 刷新

    /// <summary>合并刷新：引擎事件可能很密，界面线程上只排一次</summary>
    private void QueueRefresh()
    {
        if (_dispatcher is null) return;
        lock (this)
        {
            if (_refreshQueued) return;
            _refreshQueued = true;
        }
        _dispatcher.TryEnqueue(DispatcherQueuePriority.Low, () =>
        {
            lock (this) _refreshQueued = false;
            UpdateTray();
            StateChanged?.Invoke();
        });
    }

    private void UpdateTray()
    {
        StatusView status = Status;
        _tray?.Update(status.TrayGlyph, status.TrayText);
    }

    private IReadOnlyList<TrayIcon.MenuItem?> TrayMenu()
    {
        StatusView status = Status;
        IReadOnlyList<MacTarget> macs = AvailableMacs();
        var targets = new List<TrayIcon.MenuItem?>();
        foreach (MacTarget mac in macs)
        {
            bool current = Settings.Target?.Matches(mac) == true;
            targets.Add(new TrayIcon.MenuItem(MacTitle(mac, macs), () => SelectTarget(mac), IsChecked: current));
        }
        if (targets.Count > 0) targets.Add(null);
        targets.Add(new TrayIcon.MenuItem(Strings.EnterAddressMenu, () =>
        {
            ShowMainWindow();
            _window?.ShowAddressDialog();
        }));

        var items = new List<TrayIcon.MenuItem?>
        {
            new TrayIcon.MenuItem(Settings.Target is null ? Strings.TrayNoMac : status.TrayText.Split('\n').Last(),
                                  IsEnabled: false),
            null,
            SwitchOn
                ? new TrayIcon.MenuItem(Strings.StopSending, StopSending)
                : new TrayIcon.MenuItem(Strings.StartSending, () => StartSending(), IsEnabled: Settings.Target is not null),
            new TrayIcon.MenuItem(Strings.SendTo, Children: targets),
            new TrayIcon.MenuItem(Strings.MuteWhileSending, () =>
            {
                Settings.MuteLocal = !Settings.MuteLocal;
                ApplySettings();
            }, IsChecked: Settings.MuteLocal),
            new TrayIcon.MenuItem(Strings.UnmuteWhenMacMuted, () =>
            {
                Settings.UnmuteWhenRemoteMuted = !Settings.UnmuteWhenRemoteMuted;
                ApplySettings();
            }, IsEnabled: Settings.MuteLocal, IsChecked: Settings.UnmuteWhenRemoteMuted),
            null,
        };
        // 有新版本：可以直接从通知区域更新
        if (Updater.Latest is { } latest)
        {
            string version = latest.Version.ToString(3);
            switch (Updater.State)
            {
                case UpdateState.Available or UpdateState.DownloadFailed:
                    items.Add(new TrayIcon.MenuItem(Strings.TrayUpdate(version), InstallUpdate));
                    break;
                case UpdateState.Downloading:
                    items.Add(new TrayIcon.MenuItem(Strings.UpdateDownloading(version, Updater.Percent), IsEnabled: false));
                    break;
            }
        }
        items.Add(new TrayIcon.MenuItem(Strings.OpenEarPair, ShowMainWindow, IsDefault: true));
        items.Add(new TrayIcon.MenuItem(Strings.Exit, Quit));
        return items;
    }
}
