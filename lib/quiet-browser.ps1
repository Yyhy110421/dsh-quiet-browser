param(
  [ValidateSet('watch', 'reset', 'list', 'status')]
  [string]$Action = 'watch',
  [int]$PollMs = 200,
  [string]$StopFile = ''
)

$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($StopFile)) {
  $StopFile = Join-Path $env:TEMP 'dsh-quiet-browser.stop'
}

Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

public static class QuietBrowser
{
    public const int GWL_EXSTYLE = -20;
    public const long WS_EX_NOACTIVATE = 0x08000000L;
    public const uint SWP_NOSIZE = 0x0001;
    public const uint SWP_NOMOVE = 0x0002;
    public const uint SWP_NOACTIVATE = 0x0010;
    public const uint EVENT_SYSTEM_FOREGROUND = 0x0003;
    public const uint EVENT_OBJECT_CREATE = 0x8000;
    public const uint EVENT_OBJECT_SHOW = 0x8002;
    public const uint EVENT_OBJECT_NAMECHANGE = 0x800C;
    public const uint WINEVENT_OUTOFCONTEXT = 0x0000;
    public const uint WM_QUIT = 0x0012;

    private static readonly IntPtr HWND_BOTTOM = new IntPtr(1);
    private static readonly object Gate = new object();
    private static IntPtr Hook = IntPtr.Zero;
    private static WinEventDelegate HookProc;
    private static System.Threading.Timer PollTimer;
    private static uint MainThreadId;
    private static volatile bool Running;
    private static string StopFile = "";
    private static int PollMs = 200;
    private static IntPtr LastUser = IntPtr.Zero;

    private delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);
    private delegate void WinEventDelegate(IntPtr hWinEventHook, uint eventType, IntPtr hwnd,
        int idObject, int idChild, uint dwEventThread, uint dwmsEventTime);

    [StructLayout(LayoutKind.Sequential)]
    private struct POINT { public int X; public int Y; }

    [StructLayout(LayoutKind.Sequential)]
    private struct MSG
    {
        public IntPtr hwnd;
        public uint message;
        public IntPtr wParam;
        public IntPtr lParam;
        public uint time;
        public POINT pt;
        public uint lPrivate;
    }

    [DllImport("user32.dll")]
    private static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetWindowTextW(IntPtr hWnd, StringBuilder lpString, int nMaxCount);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetClassNameW(IntPtr hWnd, StringBuilder lpClassName, int nMaxCount);

    [DllImport("user32.dll")]
    private static extern bool IsWindow(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern bool IsWindowVisible(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern bool IsIconic(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern IntPtr GetForegroundWindow();

    [DllImport("user32.dll")]
    private static extern bool SetForegroundWindow(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern void SwitchToThisWindow(IntPtr hWnd, bool fAltTab);

    [DllImport("user32.dll", EntryPoint = "GetWindowLongPtrW")]
    private static extern IntPtr GetWindowLongPtr64(IntPtr hWnd, int nIndex);

    [DllImport("user32.dll", EntryPoint = "GetWindowLongW")]
    private static extern int GetWindowLong32(IntPtr hWnd, int nIndex);

    [DllImport("user32.dll", EntryPoint = "SetWindowLongPtrW")]
    private static extern IntPtr SetWindowLongPtr64(IntPtr hWnd, int nIndex, IntPtr dwNewLong);

    [DllImport("user32.dll", EntryPoint = "SetWindowLongW")]
    private static extern int SetWindowLong32(IntPtr hWnd, int nIndex, int dwNewLong);

    [DllImport("user32.dll")]
    private static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter,
        int X, int Y, int cx, int cy, uint uFlags);

    [DllImport("user32.dll")]
    private static extern IntPtr SetWinEventHook(uint eventMin, uint eventMax,
        IntPtr hmodWinEventProc, WinEventDelegate lpfnWinEventProc,
        uint idProcess, uint idThread, uint dwFlags);

    [DllImport("user32.dll")]
    private static extern bool UnhookWinEvent(IntPtr hWinEventHook);

    [DllImport("user32.dll")]
    private static extern int GetMessage(out MSG lpMsg, IntPtr hWnd, uint wMsgFilterMin, uint wMsgFilterMax);

    [DllImport("user32.dll")]
    private static extern bool TranslateMessage(ref MSG lpMsg);

    [DllImport("user32.dll")]
    private static extern IntPtr DispatchMessage(ref MSG lpMsg);

    [DllImport("user32.dll")]
    private static extern bool PostThreadMessage(uint idThread, uint Msg, IntPtr wParam, IntPtr lParam);

    [DllImport("kernel32.dll")]
    private static extern uint GetCurrentThreadId();

    private static IntPtr GetWindowLongPtr(IntPtr hWnd, int nIndex)
    {
        return IntPtr.Size == 8 ? GetWindowLongPtr64(hWnd, nIndex) : new IntPtr(GetWindowLong32(hWnd, nIndex));
    }

    private static IntPtr SetWindowLongPtr(IntPtr hWnd, int nIndex, IntPtr dwNewLong)
    {
        return IntPtr.Size == 8
            ? SetWindowLongPtr64(hWnd, nIndex, dwNewLong)
            : new IntPtr(SetWindowLong32(hWnd, nIndex, dwNewLong.ToInt32()));
    }

    private static string TitleOf(IntPtr hWnd)
    {
        var sb = new StringBuilder(512);
        int n = GetWindowTextW(hWnd, sb, sb.Capacity);
        return n > 0 ? sb.ToString() : "";
    }

    private static string ClassOf(IntPtr hWnd)
    {
        var sb = new StringBuilder(256);
        GetClassNameW(hWnd, sb, sb.Capacity);
        return sb.ToString();
    }

    public static bool IsTarget(IntPtr hWnd)
    {
        if (!IsWindow(hWnd) || !IsWindowVisible(hWnd)) return false;
        string title = TitleOf(hWnd);
        if (title == "dsh-browser") return true;
        if (title.StartsWith("dsh-browser [", StringComparison.Ordinal)) return true;
        if (title.StartsWith("dsh-browser \u2014", StringComparison.Ordinal)) return true;
        return false;
    }

    public static bool Apply(IntPtr hWnd)
    {
        if (!IsTarget(hWnd) || IsIconic(hWnd)) return false;
        long ex = GetWindowLongPtr(hWnd, GWL_EXSTYLE).ToInt64();
        if ((ex & WS_EX_NOACTIVATE) == 0)
        {
            SetWindowLongPtr(hWnd, GWL_EXSTYLE, new IntPtr(ex | WS_EX_NOACTIVATE));
        }
        SetWindowPos(hWnd, HWND_BOTTOM, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
        return true;
    }

    public static void Reset(IntPtr hWnd)
    {
        if (!IsWindow(hWnd)) return;
        long ex = GetWindowLongPtr(hWnd, GWL_EXSTYLE).ToInt64();
        if ((ex & WS_EX_NOACTIVATE) != 0)
        {
            SetWindowLongPtr(hWnd, GWL_EXSTYLE, new IntPtr(ex & ~WS_EX_NOACTIVATE));
        }
    }

    public static int ResetAll()
    {
        int n = 0;
        EnumWindows(delegate(IntPtr h, IntPtr l)
        {
            if (IsTarget(h)) { Reset(h); n++; }
            return true;
        }, IntPtr.Zero);
        return n;
    }

    public static string[] ListTitles()
    {
        var list = new List<string>();
        EnumWindows(delegate(IntPtr h, IntPtr l)
        {
            if (IsTarget(h)) list.Add(TitleOf(h));
            return true;
        }, IntPtr.Zero);
        return list.ToArray();
    }

    public static string ForegroundTitle()
    {
        IntPtr fg = GetForegroundWindow();
        return fg == IntPtr.Zero ? "" : TitleOf(fg);
    }

    public static string[] TargetDetails()
    {
        var list = new List<string>();
        EnumWindows(delegate(IntPtr h, IntPtr l)
        {
            if (!IsTarget(h)) return true;
            long ex = GetWindowLongPtr(h, GWL_EXSTYLE).ToInt64();
            string state = (ex & WS_EX_NOACTIVATE) != 0 ? "noactivate" : "normal";
            list.Add(TitleOf(h) + "\t" + state);
            return true;
        }, IntPtr.Zero);
        return list.ToArray();
    }

    private static IntPtr FindFallbackUser()
    {
        IntPtr found = IntPtr.Zero;
        EnumWindows(delegate(IntPtr h, IntPtr l)
        {
            if (h == IntPtr.Zero) return true;
            if (!IsWindowVisible(h) || IsIconic(h)) return true;
            if (IsTarget(h)) return true;
            if (TitleOf(h) == "") return true;
            found = h;
            return false;
        }, IntPtr.Zero);
        return found;
    }

    private static void RestoreForeground()
    {
        IntPtr prev = LastUser;
        if (prev == IntPtr.Zero || !IsWindow(prev) || !IsWindowVisible(prev)) return;
        if (IsTarget(prev)) return;
        SetForegroundWindow(prev);
        if (GetForegroundWindow() == prev) return;
        SwitchToThisWindow(prev, true);
    }

    private static void ApplyAll()
    {
        IntPtr fg = GetForegroundWindow();
        if (fg != IntPtr.Zero && !IsTarget(fg) && IsWindowVisible(fg))
        {
            LastUser = fg;
        }
        else if (LastUser == IntPtr.Zero)
        {
            LastUser = FindFallbackUser();
        }

        EnumWindows(delegate(IntPtr h, IntPtr l)
        {
            if (IsTarget(h)) Apply(h);
            return true;
        }, IntPtr.Zero);

        if (fg != IntPtr.Zero && IsTarget(fg)) RestoreForeground();
    }

    private static void OnWinEvent(IntPtr hWinEventHook, uint eventType, IntPtr hwnd,
        int idObject, int idChild, uint dwEventThread, uint dwmsEventTime)
    {
        if (idObject != 0 || idChild != 0) return;
        if (eventType == EVENT_SYSTEM_FOREGROUND)
        {
            if (IsTarget(hwnd))
            {
                Apply(hwnd);
                RestoreForeground();
            }
            else if (IsWindowVisible(hwnd))
            {
                LastUser = hwnd;
            }
            return;
        }
        if (eventType == EVENT_OBJECT_CREATE || eventType == EVENT_OBJECT_SHOW || eventType == EVENT_OBJECT_NAMECHANGE)
        {
            if (IsTarget(hwnd))
            {
                Apply(hwnd);
                if (GetForegroundWindow() == hwnd) RestoreForeground();
            }
        }
    }

    private static void Stop()
    {
        lock (Gate)
        {
            if (!Running) return;
            Running = false;
        }
        try { if (PollTimer != null) { PollTimer.Dispose(); PollTimer = null; } } catch { }
        try { if (Hook != IntPtr.Zero) { UnhookWinEvent(Hook); Hook = IntPtr.Zero; } } catch { }
        try { ResetAll(); } catch { }
        try { PostThreadMessage(MainThreadId, WM_QUIT, IntPtr.Zero, IntPtr.Zero); } catch { }
    }

    public static void Run(int pollMs, string stopFile)
    {
        PollMs = Math.Max(50, pollMs);
        StopFile = stopFile ?? "";
        MainThreadId = GetCurrentThreadId();
        Running = true;
        HookProc = new WinEventDelegate(OnWinEvent);
        Hook = SetWinEventHook(EVENT_SYSTEM_FOREGROUND, EVENT_OBJECT_NAMECHANGE,
            IntPtr.Zero, HookProc, 0, 0, WINEVENT_OUTOFCONTEXT);

        ApplyAll();
        PollTimer = new System.Threading.Timer(delegate(object state)
        {
            try
            {
                if (!Running) return;
                if (StopFile != "" && File.Exists(StopFile))
                {
                    Stop();
                    return;
                }
                ApplyAll();
            }
            catch { }
        }, null, PollMs, PollMs);

        MSG msg;
        while (Running && GetMessage(out msg, IntPtr.Zero, 0, 0) > 0)
        {
            TranslateMessage(ref msg);
            DispatchMessage(ref msg);
        }
        Stop();
    }
}
'@

switch ($Action) {
  'watch' {
    [QuietBrowser]::Run($PollMs, $StopFile)
  }
  'reset' {
    $n = [QuietBrowser]::ResetAll()
    Write-Output ("reset=" + $n)
  }
  'list' {
    $titles = @([QuietBrowser]::ListTitles())
    ConvertTo-Json -InputObject $titles -Compress
  }
  'status' {
    $fg = [QuietBrowser]::ForegroundTitle()
    $targets = @([QuietBrowser]::TargetDetails())
    [pscustomobject]@{ foreground = $fg; targets = $targets } | ConvertTo-Json -Compress
  }
}
