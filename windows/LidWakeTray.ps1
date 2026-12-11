# LidWake tray app for Windows - a thin UI over lidwake.ps1 (dot-sourced, so its
# functions run in-process), plus the fake lock screen.
#
# Fake lock screen: a full-screen cover that looks like a lock screen. The PC is NOT
# locked underneath - apps, Claude, downloads keep running as a signed-in session -
# but someone who opens the lid sees a lock screen and needs your Windows password.
# It's a privacy cover, not real security: Ctrl+Alt+Del still works, for one.
#
# Keep this file pure ASCII: Windows PowerShell 5.1 reads BOM-less scripts as ANSI.

$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path

$single = New-Object System.Threading.Mutex($false, 'Local\LidWake.tray')
$gotIt = $false
try { $gotIt = $single.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $gotIt = $true }
if (-not $gotIt) { exit 0 }   # already running

. (Join-Path $here 'lidwake.ps1')
$script:Self = Join-Path $here 'lidwake.ps1'
Add-Type -AssemblyName System.Windows.Forms, System.Drawing

# C# 5 only (that's what Windows PowerShell 5.1 compiles): no $"", ?., => members, nameof.
Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Drawing.Text;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Windows.Forms;
using Microsoft.Win32;

namespace LidWakeWin {

static class Native {
    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    public static extern bool LogonUser(string user, string domain, string password, int logonType, int provider, out IntPtr token);
    [DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr handle);
    public delegate IntPtr HookProc(int code, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll", SetLastError = true)] public static extern IntPtr SetWindowsHookEx(int id, HookProc proc, IntPtr module, uint thread);
    [DllImport("user32.dll")] public static extern bool UnhookWindowsHookEx(IntPtr hook);
    [DllImport("user32.dll")] public static extern IntPtr CallNextHookEx(IntPtr hook, int code, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")] public static extern short GetAsyncKeyState(int vk);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr GetModuleHandle(string name);
    [DllImport("user32.dll")] public static extern IntPtr RegisterPowerSettingNotification(IntPtr recipient, ref Guid setting, int flags);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hwnd);
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr hwnd, IntPtr after, int x, int y, int cx, int cy, uint flags);
}

public static class Password {
    // Checks the signed-in user's Windows password (the account password, not a Hello PIN).
    // One logon attempt per call, so a wrong guess counts once toward any lockout policy.
    public static bool Verify(string password) {
        if (string.IsNullOrEmpty(password)) return false;
        IntPtr token;
        if (Native.LogonUser(Environment.UserName, Environment.UserDomainName, password, 2, 0, out token)) {
            Native.CloseHandle(token);
            return true;
        }
        return false;
    }

    // Asks for the password once; only a password that verifies turns the cover on,
    // so it can never show up on a PC where it couldn't be dismissed.
    public static bool Confirm(string text) {
        Form f = new Form();
        f.Text = "LidWake";
        f.FormBorderStyle = FormBorderStyle.FixedDialog;
        f.MaximizeBox = false; f.MinimizeBox = false; f.ShowInTaskbar = true; f.TopMost = true;
        f.StartPosition = FormStartPosition.CenterScreen;
        f.ClientSize = new Size(400, 160);
        Label l = new Label(); l.Text = text; l.SetBounds(12, 12, 376, 48);
        TextBox t = new TextBox(); t.UseSystemPasswordChar = true; t.SetBounds(12, 64, 376, 24);
        Label err = new Label(); err.ForeColor = Color.Firebrick; err.SetBounds(12, 94, 376, 20);
        Button ok = new Button(); ok.Text = "OK"; ok.SetBounds(232, 122, 75, 26);
        Button cancel = new Button(); cancel.Text = "Cancel"; cancel.DialogResult = DialogResult.Cancel; cancel.SetBounds(313, 122, 75, 26);
        ok.Click += delegate {
            err.Text = "Checking..."; err.Refresh();
            if (Verify(t.Text)) { f.DialogResult = DialogResult.OK; }
            else { err.Text = "That isn't the Windows password for " + Environment.UserName + "."; t.SelectAll(); t.Focus(); }
        };
        f.AcceptButton = ok; f.CancelButton = cancel;
        f.Controls.AddRange(new Control[] { l, t, err, ok, cancel });
        using (f) { return f.ShowDialog() == DialogResult.OK; }
    }
}

// Swallows the Windows keys, Alt+Tab/Esc/F4/Space and Ctrl+Esc / Ctrl+Shift+Esc while
// the cover is up. Ctrl+Alt+Del and Win+L can't be blocked by any app (by design).
static class KeyBlocker {
    static Native.HookProc proc = Callback;
    static IntPtr hook = IntPtr.Zero;

    public static void Enable() {
        if (hook == IntPtr.Zero) hook = Native.SetWindowsHookEx(13, proc, Native.GetModuleHandle(null), 0);
    }
    public static void Disable() {
        if (hook != IntPtr.Zero) { Native.UnhookWindowsHookEx(hook); hook = IntPtr.Zero; }
    }
    static IntPtr Callback(int code, IntPtr wParam, IntPtr lParam) {
        if (code >= 0) {
            int vk = Marshal.ReadInt32(lParam);
            int flags = Marshal.ReadInt32(lParam, 8);
            bool alt = (flags & 0x20) != 0;
            bool ctrl = (Native.GetAsyncKeyState(0x11) & 0x8000) != 0;
            if (vk == 0x5B || vk == 0x5C) return (IntPtr)1;
            if (alt && (vk == 0x09 || vk == 0x1B || vk == 0x73 || vk == 0x20)) return (IntPtr)1;
            if (ctrl && vk == 0x1B) return (IntPtr)1;
        }
        return Native.CallNextHookEx(hook, code, wParam, lParam);
    }
}

// Hidden window that hears lid / display power events and monitor changes.
class PowerWatcher : NativeWindow {
    static Guid LidGuid = new Guid("BA3E0F4D-B817-4094-A2D1-D56379E6A0F3");      // GUID_LIDSWITCH_STATE_CHANGE
    static Guid DisplayGuid = new Guid("6FE69556-704A-47A0-8F24-C28D936FDA47");  // GUID_CONSOLE_DISPLAY_STATE
    int lid = -1, display = -1;

    public PowerWatcher() {
        CreateHandle(new CreateParams());
        Guid a = LidGuid, b = DisplayGuid;
        Native.RegisterPowerSettingNotification(Handle, ref a, 0);
        Native.RegisterPowerSettingNotification(Handle, ref b, 0);
    }

    protected override void WndProc(ref Message m) {
        if (m.Msg == 0x218 && m.WParam.ToInt64() == 0x8013 && m.LParam != IntPtr.Zero) {
            // POWERBROADCAST_SETTING: GUID (16 bytes), DataLength (4), Data
            Guid g = (Guid)Marshal.PtrToStructure(m.LParam, typeof(Guid));
            int v = Marshal.ReadInt32(m.LParam, 20);
            if (g == LidGuid) {
                if (lid == 0 && v == 1) FakeLock.Trigger();      // lid opened
                lid = v;
            } else if (g == DisplayGuid) {
                if (display == 0 && v != 0) FakeLock.Trigger();  // screen woke up
                display = v;
            }
        } else if (m.Msg == 0x7E) {   // WM_DISPLAYCHANGE
            FakeLock.ScreensChanged();
        }
        base.WndProc(ref m);
    }
}

class LockForm : Form {
    public readonly bool IsPrimary;
    Bitmap cache;
    TextBox box;
    Timer clock;
    string message = "";
    Image avatar;

    public LockForm(Screen screen, Image background, Image avatar) {
        IsPrimary = screen.Primary;
        this.avatar = avatar;
        FormBorderStyle = FormBorderStyle.None;
        StartPosition = FormStartPosition.Manual;
        Bounds = screen.Bounds;
        TopMost = true;
        ShowInTaskbar = false;
        BackColor = Color.Black;
        DoubleBuffered = true;
        Text = "LidWake";

        cache = new Bitmap(Math.Max(1, Bounds.Width), Math.Max(1, Bounds.Height));
        using (Graphics g = Graphics.FromImage(cache)) {
            Rectangle r = new Rectangle(0, 0, cache.Width, cache.Height);
            if (background != null) {
                g.InterpolationMode = InterpolationMode.HighQualityBicubic;
                float scale = Math.Max((float)r.Width / background.Width, (float)r.Height / background.Height);
                int w = (int)Math.Ceiling(background.Width * scale), h = (int)Math.Ceiling(background.Height * scale);
                Rectangle dest = new Rectangle((r.Width - w) / 2, (r.Height - h) / 2, w, h);
                using (ImageAttributes ia = new ImageAttributes()) {
                    ia.SetWrapMode(WrapMode.TileFlipXY);
                    g.DrawImage(background, dest, 0, 0, background.Width, background.Height, GraphicsUnit.Pixel, ia);
                }
            } else {
                using (LinearGradientBrush b = new LinearGradientBrush(r, Color.FromArgb(28, 52, 92), Color.FromArgb(8, 12, 24), 90f)) g.FillRectangle(b, r);
            }
            using (SolidBrush shade = new SolidBrush(Color.FromArgb(70, 0, 0, 0))) g.FillRectangle(shade, r);
        }

        if (IsPrimary) {
            box = new TextBox();
            box.UseSystemPasswordChar = true;
            box.Font = new Font("Segoe UI", 15f, FontStyle.Regular, GraphicsUnit.Pixel);
            box.Width = 300;
            box.BorderStyle = BorderStyle.FixedSingle;
            box.KeyDown += delegate(object s, KeyEventArgs e) {
                if (e.KeyCode == Keys.Enter) { e.SuppressKeyPress = true; FakeLock.TryUnlock(box.Text, this); }
            };
            Controls.Add(box);
        }
        clock = new Timer();
        clock.Interval = 1000;
        clock.Tick += delegate { Invalidate(); };
        clock.Start();
    }

    int CenterY { get { return ClientSize.Height / 2 + 40; } }

    protected override void OnLayout(LayoutEventArgs e) {
        base.OnLayout(e);
        if (box != null) { box.Left = (ClientSize.Width - box.Width) / 2; box.Top = CenterY + 120; }
    }

    protected override void OnShown(EventArgs e) { base.OnShown(e); FocusBox(); }

    public void FocusBox() { if (box != null) { box.Focus(); } }
    public void ClearBox() { if (box != null) { box.Text = ""; box.Focus(); } }
    public void SetMessage(string text) { message = text; Invalidate(); Update(); }
    public bool BoxEnabled { set { if (box != null) box.Enabled = value; } }

    protected override void OnFormClosing(FormClosingEventArgs e) {
        if (!FakeLock.Unlocking) { e.Cancel = true; return; }   // Alt+F4 and friends
        base.OnFormClosing(e);
    }

    protected override void OnFormClosed(FormClosedEventArgs e) {
        clock.Stop(); clock.Dispose(); cache.Dispose();
        base.OnFormClosed(e);
    }

    protected override void OnPaintBackground(PaintEventArgs e) { }

    protected override void OnPaint(PaintEventArgs e) {
        Graphics g = e.Graphics;
        g.DrawImageUnscaled(cache, 0, 0);
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.TextRenderingHint = TextRenderingHint.AntiAliasGridFit;
        int w = ClientSize.Width;
        StringFormat center = new StringFormat(); center.Alignment = StringAlignment.Center;
        DateTimeFormatInfo dtf = CultureInfo.CurrentCulture.DateTimeFormat;
        DateTime now = DateTime.Now;
        string time = now.ToString(dtf.ShortTimePattern.Replace("tt", "").Trim());
        string date = now.ToString("dddd") + ", " + now.ToString(dtf.MonthDayPattern);

        using (Font big = new Font("Segoe UI Semibold", 110f, FontStyle.Regular, GraphicsUnit.Pixel))
        using (Font mid = new Font("Segoe UI", 24f, FontStyle.Regular, GraphicsUnit.Pixel)) {
            float top = ClientSize.Height * 0.10f;
            g.DrawString(time, big, Brushes.White, new RectangleF(0, top, w, 150), center);
            g.DrawString(date, mid, Brushes.White, new RectangleF(0, top + 150, w, 40), center);
        }
        if (!IsPrimary) return;

        int r = 70, cx = w / 2, cy = CenterY - 20;
        Rectangle circle = new Rectangle(cx - r, cy - r, 2 * r, 2 * r);
        using (GraphicsPath clip = new GraphicsPath()) {
            clip.AddEllipse(circle);
            if (avatar != null) {
                g.SetClip(clip);
                g.InterpolationMode = InterpolationMode.HighQualityBicubic;
                g.DrawImage(avatar, circle);
                g.ResetClip();
            } else {
                using (SolidBrush b = new SolidBrush(Color.FromArgb(120, 255, 255, 255))) g.FillPath(b, clip);
                string initial = FakeLock.DisplayName.Length > 0 ? FakeLock.DisplayName.Substring(0, 1).ToUpper() : "?";
                using (Font f = new Font("Segoe UI Semibold", 64f, FontStyle.Regular, GraphicsUnit.Pixel)) {
                    StringFormat vc = new StringFormat(); vc.Alignment = StringAlignment.Center; vc.LineAlignment = StringAlignment.Center;
                    g.DrawString(initial, f, Brushes.White, circle, vc);
                }
            }
        }
        using (Font name = new Font("Segoe UI Semibold", 26f, FontStyle.Regular, GraphicsUnit.Pixel))
            g.DrawString(FakeLock.DisplayName, name, Brushes.White, new RectangleF(0, cy + r + 14, w, 40), center);
        using (Font small = new Font("Segoe UI", 15f, FontStyle.Regular, GraphicsUnit.Pixel)) {
            g.DrawString("Password", small, Brushes.Gainsboro, new RectangleF(0, CenterY + 94, w, 24), center);
            if (message.Length > 0)
                g.DrawString(message, small, Brushes.White, new RectangleF(0, CenterY + 162, w, 24), center);
        }
    }
}

public static class FakeLock {
    // Set by the tray app: the cover only shows itself during a LidWake session.
    public static bool Armed;
    public static string DisplayName = Environment.UserName;
    internal static bool Unlocking;
    static List<LockForm> forms = new List<LockForm>();
    static PowerWatcher watcher;
    static Timer front;

    public static bool IsShowing { get { return forms.Count > 0; } }

    public static void Start() { if (watcher == null) watcher = new PowerWatcher(); }

    internal static void Trigger() { if (Armed) Show(); }

    internal static void ScreensChanged() {
        // A display was added or removed while covered: rebuild so every screen stays covered.
        if (!IsShowing) return;
        CloseForms();
        Show();
    }

    public static void Show() {
        if (IsShowing) return;
        Image bg = LoadWallpaper();
        Image avatar = LoadAvatar();
        try {
            foreach (Screen s in Screen.AllScreens) {
                LockForm f = new LockForm(s, bg, avatar);
                forms.Add(f);
                f.Show();
            }
        } finally {
            if (bg != null) bg.Dispose();   // each form keeps its own rendered copy
        }
        KeyBlocker.Enable();
        front = new Timer();
        front.Interval = 500;
        front.Tick += delegate { KeepInFront(); };
        front.Start();
        KeepInFront();
    }

    static void KeepInFront() {
        LockForm primary = null;
        foreach (LockForm f in forms) {
            Native.SetWindowPos(f.Handle, new IntPtr(-1), 0, 0, 0, 0, 0x0001 | 0x0002 | 0x0010);  // TOPMOST, no move/size/activate
            if (f.IsPrimary) primary = f;
        }
        if (primary == null && forms.Count > 0) primary = forms[0];
        if (primary != null && !primary.ContainsFocus) {
            primary.Activate();
            Native.SetForegroundWindow(primary.Handle);
            primary.FocusBox();
        }
    }

    // Windows locks an account out after 10 wrong passwords in 10 minutes by default, and every
    // try here is a real logon attempt. So: at most 6 wrong tries per 15 minutes, which keeps
    // the real account usable no matter how many times someone guesses.
    const int MaxFailures = 6;
    static readonly TimeSpan FailureWindow = TimeSpan.FromMinutes(15);
    static Queue<DateTime> failureTimes = new Queue<DateTime>();

    internal static void TryUnlock(string password, LockForm f) {
        DateTime now = DateTime.Now;
        while (failureTimes.Count > 0 && now - failureTimes.Peek() > FailureWindow) failureTimes.Dequeue();
        if (failureTimes.Count >= MaxFailures) {
            f.SetMessage("Too many wrong passwords. Try again at " + (failureTimes.Peek() + FailureWindow).ToString("t") + ".");
            f.ClearBox();
            return;
        }
        if (string.IsNullOrEmpty(password)) return;
        f.SetMessage("");
        f.BoxEnabled = false;
        bool ok = Password.Verify(password);
        f.BoxEnabled = true;
        if (ok) { failureTimes.Clear(); Hide(); return; }
        failureTimes.Enqueue(now);
        int left = MaxFailures - failureTimes.Count;
        f.SetMessage(left > 0 ? "The password is incorrect. Try again."
                              : "Too many wrong passwords. Try again at " + (failureTimes.Peek() + FailureWindow).ToString("t") + ".");
        f.ClearBox();
    }

    public static void Hide() {
        CloseForms();
    }

    static void CloseForms() {
        KeyBlocker.Disable();
        if (front != null) { front.Stop(); front.Dispose(); front = null; }
        Unlocking = true;
        try {
            foreach (LockForm f in forms) { f.Close(); f.Dispose(); }
            forms.Clear();
        } finally { Unlocking = false; }
    }

    // The desktop wallpaper, shrunk to a thumbnail; drawing it full-screen blurs it.
    static Image LoadWallpaper() {
        try {
            string path = null;
            using (RegistryKey k = Registry.CurrentUser.OpenSubKey(@"Control Panel\Desktop")) {
                if (k != null) path = k.GetValue("WallPaper") as string;
            }
            if (string.IsNullOrEmpty(path) || !File.Exists(path))
                path = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), @"Microsoft\Windows\Themes\TranscodedWallpaper");
            if (!File.Exists(path)) return null;
            using (MemoryStream ms = new MemoryStream(File.ReadAllBytes(path)))
            using (Image img = Image.FromStream(ms)) {
                int w = Math.Max(16, img.Width / 24), h = Math.Max(9, img.Height / 24);
                Bitmap small = new Bitmap(w, h);
                using (Graphics g = Graphics.FromImage(small)) {
                    g.InterpolationMode = InterpolationMode.HighQualityBilinear;
                    g.DrawImage(img, 0, 0, w, h);
                }
                return small;
            }
        } catch { return null; }
    }

    // The account picture Windows shows on its own sign-in screen, if there is one.
    static Image LoadAvatar() {
        try {
            string sid = WindowsIdentity.GetCurrent().User.Value;
            using (RegistryKey k = Registry.LocalMachine.OpenSubKey(@"SOFTWARE\Microsoft\Windows\CurrentVersion\AccountPicture\Users\" + sid)) {
                if (k == null) return null;
                foreach (string name in new string[] { "Image448", "Image240", "Image192" }) {
                    string path = k.GetValue(name) as string;
                    if (!string.IsNullOrEmpty(path) && File.Exists(path)) {
                        using (MemoryStream ms = new MemoryStream(File.ReadAllBytes(path)))
                        using (Image img = Image.FromStream(ms)) return new Bitmap(img);
                    }
                }
            }
        } catch { }
        return null;
    }
}

}
'@

if ($env:LIDWAKE_TRAY_CHECK -eq '1') { Write-Output 'tray: compiled'; exit 0 }   # used by windows/test.ps1
[System.Windows.Forms.Application]::EnableVisualStyles()

# ---- icon ----------------------------------------------------------------------

function Test-LightTaskbar {
  try { return (Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -Name SystemUsesLightTheme -ErrorAction Stop).SystemUsesLightTheme -eq 1 }
  catch { return $false }
}

# A cup: outlined when idle, filled (with steam) while a session keeps the PC awake.
function New-CupIcon([bool]$active) {
  $bmp = New-Object System.Drawing.Bitmap 32, 32
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
  $color = if (Test-LightTaskbar) { [System.Drawing.Color]::FromArgb(32, 32, 32) } else { [System.Drawing.Color]::White }
  $pen = New-Object System.Drawing.Pen $color, 2.5
  $brush = New-Object System.Drawing.SolidBrush $color
  if ($active) {
    $g.FillRectangle($brush, 5, 13, 16, 12)
    $g.DrawLine($pen, 9, 3, 9, 9); $g.DrawLine($pen, 13, 2, 13, 9); $g.DrawLine($pen, 17, 3, 17, 9)
  } else {
    $g.DrawRectangle($pen, 5, 13, 16, 12)
  }
  $g.DrawArc($pen, 18, 14, 9, 9, -90, 180)
  $g.DrawLine($pen, 2, 29, 26, 29)
  $g.Dispose(); $pen.Dispose(); $brush.Dispose()
  return [System.Drawing.Icon]::FromHandle($bmp.GetHicon())
}

$script:Icons = @{ $true = (New-CupIcon $true); $false = (New-CupIcon $false) }

# ---- tray ----------------------------------------------------------------------

$script:Tray = New-Object System.Windows.Forms.NotifyIcon
$script:Menu = New-Object System.Windows.Forms.ContextMenuStrip
$Tray.ContextMenuStrip = $Menu
$Tray.Icon = $Icons[$false]
$Tray.Text = 'LidWake'

function Show-Error([string]$msg) {
  $Tray.ShowBalloonTip(6000, 'LidWake', ($msg -replace '^lidwake: ', ''), [System.Windows.Forms.ToolTipIcon]::Warning)
}

function Invoke-Safely([scriptblock]$body) {
  try { . $body } catch { Show-Error $_.Exception.Message }
  Update-Tray
}

function Add-Item($parent, [string]$text, [scriptblock]$action = $null, $tag = $null, [bool]$checked = $false, [bool]$enabled = $true) {
  $i = New-Object System.Windows.Forms.ToolStripMenuItem $text
  $i.Tag = $tag
  $i.Checked = $checked
  $i.Enabled = $enabled
  if ($action) { $i.Add_Click($action) }
  if ($parent -is [System.Windows.Forms.ContextMenuStrip]) { $null = $parent.Items.Add($i) } else { $null = $parent.DropDownItems.Add($i) }
  return $i
}

function Add-Separator { $null = $Menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator)) }

function Start-FromTray([string[]]$events) {
  $a = @($events) + @('--background')
  if ((Get-Config 'DISPLAY') -eq 'on') { $a += '--display' }
  Invoke-Start $a
}

function Update-Menu {
  $Menu.Items.Clear()
  $s = Get-LidWakeStatus -Quick
  if ($s.active) {
    $null = Add-Item $Menu "Awake since $(Format-Clock $s.started) - ends at the first of:" -enabled $false
    foreach ($c in @($s.conditions)) {
      $detail = Get-ConditionDetail ([pscustomobject]@{ Type = $c.type; Arg = $c.arg })
      $item = Add-Item $Menu ("    #{0}  {1} {2}" -f $c.id, $c.label, $detail).TrimEnd()
      if ($c.type -in 'deadline', 'limit') {
        $null = Add-Item $item '+30 minutes' { $id = [string]$this.Tag; Invoke-Safely { Invoke-Extend $id '30m' } } $c.id
      }
      $null = Add-Item $item 'Remove' { $id = [string]$this.Tag; Invoke-Safely { Invoke-Remove $id } } $c.id
    }
    if (@($s.conditions).Count -eq 0) { $null = Add-Item $Menu '    (nothing - runs until you stop it)' -enabled $false }
    $add = Add-Item $Menu 'Add an event'
    $null = Add-Item $add 'Claude finishes a reply' { Invoke-Safely { Invoke-Add @('--claude') } }
    foreach ($d in @(@('30m', 'Timer: 30 minutes'), @('1h', 'Timer: 1 hour'), @('2h', 'Timer: 2 hours'))) {
      $null = Add-Item $add $d[1] { $v = [string]$this.Tag; Invoke-Safely { Invoke-Add @('--for', $v) } } $d[0]
    }
    $null = Add-Item $add 'Charger is unplugged' { Invoke-Safely { Invoke-Add @('--unplug') } }
    $then = Add-Item $Menu 'When it ends'
    foreach ($t in @(@('sleep', 'Sleep'), @('hibernate', 'Hibernate'), @('shutdown', 'Shut down'), @('none', 'Do nothing'))) {
      $null = Add-Item $then $t[1] { $v = [string]$this.Tag; Invoke-Safely { Invoke-Set 'then' $v } } $t[0] ($s.then -eq $t[0])
    }
    $null = Add-Item $Menu 'Keep the display on' {
      $on = -not $this.Checked
      Invoke-Safely { Invoke-Set 'display' $(if ($on) { 'on' } else { 'off' }); Set-Config 'DISPLAY' $(if ($on) { 'on' } else { 'off' }) }
    } -checked ([bool]$s.display)
  } else {
    $null = Add-Item $Menu 'Idle - closing the lid sleeps this PC' -enabled $false
    if ($s.last) { $null = Add-Item $Menu "Last session ended $(Format-Clock $s.last.at): $($s.last.reason)" -enabled $false }
    $start = Add-Item $Menu 'Keep awake with the lid closed'
    foreach ($e in @(@('claude', 'Until Claude finishes'), @('30m', 'For 30 minutes'), @('1h', 'For 1 hour'), @('2h', 'For 2 hours'), @('4h', 'For 4 hours'), @('', 'Until I stop it'))) {
      $null = Add-Item $start $e[1] {
        $v = [string]$this.Tag
        Invoke-Safely {
          if ($v -eq 'claude') { Start-FromTray @('--claude') } elseif ($v) { Start-FromTray @('--for', $v) } else { Start-FromTray @() }
        }
      } $e[0]
    }
    $null = Add-Item $Menu 'Keep the display on' {
      $on = -not $this.Checked
      Invoke-Safely { Set-Config 'DISPLAY' $(if ($on) { 'on' } else { 'off' }) }
    } -checked ((Get-Config 'DISPLAY') -eq 'on')
  }

  Add-Separator
  $null = Add-Item $Menu 'Fake lock screen when the lid opens' {
    $on = -not $this.Checked
    Invoke-Safely {
      if ($on) {
        if ([LidWakeWin.Password]::Confirm('Enter your Windows password (not your PIN) to turn on the fake lock screen. It is checked on this PC and never stored.')) {
          Set-Config 'FAKE_LOCK' '1'
        }
      } else { Set-Config 'FAKE_LOCK' '0' }
    }
  } -checked ((Get-Config 'FAKE_LOCK') -eq '1')
  $null = Add-Item $Menu 'Show fake lock screen now' {
    Invoke-Safely {
      if ((Get-Config 'FAKE_LOCK') -ne '1') {
        if (-not [LidWakeWin.Password]::Confirm('Enter your Windows password (not your PIN) first, so you know it works on the lock screen.')) { return }
        Set-Config 'FAKE_LOCK' '1'
      }
      [LidWakeWin.FakeLock]::Show()
    }
  }

  $remote = Add-Item $Menu 'Remote control (phone)'
  $null = Add-Item $remote 'Open the remote page' { Invoke-Safely { Invoke-Remote @('--open') } }
  $null = Add-Item $remote 'Copy the link (open it on your phone)' {
    Invoke-Safely {
      [System.Windows.Forms.Clipboard]::SetText((Get-RemoteLink))
      $Tray.ShowBalloonTip(4000, 'LidWake', "Link copied. It contains your access key - don't share it.", [System.Windows.Forms.ToolTipIcon]::Info)
    }
  }
  $mode = Get-Config 'PUBLIC'; if (-not $mode) { $mode = 'off' }
  $null = Add-Item $remote "Reachable from: $(@{ relay = 'anywhere (relay)'; cloudflare = 'anywhere (Cloudflare)'; tailscale = 'anywhere (Tailscale)'; off = 'this PC only' }[$mode])" -enabled $false

  Add-Separator
  if ($s.active) {
    $null = Add-Item $Menu "End now (then: $($s.then))" { Invoke-Safely { Invoke-End } }
    $null = Add-Item $Menu 'Stop (just let the lid sleep the PC again)' { Invoke-Safely { Invoke-Stop } }
  }
  if ($null -ne $s.battery) {
    $null = Add-Item $Menu "Battery: $($s.battery)% ($(if ($s.ac) { 'on AC' } else { 'on battery' }))" -enabled $false
  }
  $null = Add-Item $Menu 'Open log' { Invoke-Safely { if (Test-Path -LiteralPath $LogFile) { Start-Process notepad.exe -ArgumentList ('"{0}"' -f $LogFile) } } }
  $null = Add-Item $Menu 'Quit LidWake tray' {
    $Tray.Visible = $false
    [System.Windows.Forms.Application]::Exit()
  }
}

$script:Ticks = 0
$script:WasActive = $null
function Update-Tray {
  try {
    $active = [bool](Test-Running)
    if ($active -ne $script:WasActive) { $Tray.Icon = $Icons[$active]; $script:WasActive = $active }
    $tip = 'LidWake - idle'
    if ($active) { $tip = 'LidWake - awake until: ' + (@(Get-Conditions | ForEach-Object { $_.Label }) -join ', ') }
    if ($tip.Length -gt 63) { $tip = $tip.Substring(0, 60) + '...' }   # NotifyIcon.Text limit
    $Tray.Text = $tip
    [LidWakeWin.FakeLock]::Armed = $active -and ((Get-Config 'FAKE_LOCK') -eq '1')
    # Watchdog: if a session died without cleaning up, put the lid action back (every ~30 s).
    $script:Ticks++
    if (($script:Ticks % 10) -eq 0) {
      if (-not $active) { Invoke-Recover '--if-crashed' }
      # Keep the remote server running (what launchd's KeepAlive does on a Mac).
      if (-not (Get-RemoteProcess)) { Start-Remote }
    }
  } catch {}
}

$Menu.Add_Opening({
  try { Update-Menu } catch { Show-Error $_.Exception.Message }
  $_.Cancel = $false
})
$Tray.Add_MouseClick({
  if ($_.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
    $m = [System.Windows.Forms.NotifyIcon].GetMethod('ShowContextMenu', [Reflection.BindingFlags]'Instance,NonPublic')
    if ($m) { $null = $m.Invoke($Tray, $null) }
  }
})

try {
  $fullName = ([ADSI]"WinNT://$env:COMPUTERNAME/$env:USERNAME,user").FullName
  if ($fullName) { [LidWakeWin.FakeLock]::DisplayName = [string]$fullName }
} catch {}

try { Invoke-Recover '--if-crashed' } catch {}
[LidWakeWin.FakeLock]::Start()
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 3000
$timer.Add_Tick({ Update-Tray })
$timer.Start()
Update-Tray
$Tray.Visible = $true

[System.Windows.Forms.Application]::Run()

$timer.Stop()
$Tray.Visible = $false
$Tray.Dispose()
$single.ReleaseMutex()
