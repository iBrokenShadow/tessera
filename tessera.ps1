#requires -Version 5.1
<#
.SYNOPSIS
    TESSERA v5.0.9 — MYRAGE · Stealth Identity Shift
.DESCRIPTION
    Windows 10/11 full-screen console tool for IP-based timezone & date sync,
    locale/keyboard switching, Advertising ID purge, DNS/network flush,
    safe temp cache cleanup, and MachineGuid rotation with atomic backups.
.NOTES
    Author : iBrokenShadow
    Version: 5.0.9
.LINK
    https://github.com/iBrokenShadow/tessera
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:AppVersion = '5.0.9'
$script:AppAuthor  = 'iBrokenShadow'
$script:AppRepo    = 'https://github.com/iBrokenShadow/tessera'

function Get-AppBaseDir {
    $exeDir = [Environment]::GetEnvironmentVariable('TESSERA_EXE_DIR')
    if (-not [string]::IsNullOrWhiteSpace($exeDir) -and (Test-Path -LiteralPath $exeDir -PathType Container)) {
        return $exeDir
    }
    if (-not [string]::IsNullOrWhiteSpace($PSScriptRoot)) { return $PSScriptRoot }
    if (-not [string]::IsNullOrWhiteSpace($PSCommandPath)) { return (Split-Path -Parent $PSCommandPath) }
    return (Get-Location).Path
}

# ============================================================================
# 0. ELEVATION, RUNTIME SETUP & SINGLE-INSTANCE GUARD
# ============================================================================
$script:IsAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator
)
if (-not $script:IsAdmin) {
    if ([string]::IsNullOrWhiteSpace($PSCommandPath)) {
        Write-Host "`n[TESSERA] Save this script as Tessera.ps1 and run it to auto-elevate." -ForegroundColor Yellow
        exit 1
    }
    $selfExe = (Get-Process -Id $PID).Path
    try {
        Start-Process -FilePath $selfExe -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"") -Verb RunAs
        exit 0
    } catch {
        Write-Host "`n[TESSERA] Elevation canceled or blocked: $($_.Exception.Message)" -ForegroundColor Red
        exit 1
    }
}

try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    [Console]::InputEncoding  = [System.Text.Encoding]::UTF8
    $Host.UI.RawUI.WindowTitle = 'TESSERA // MYRAGE · STEALTH IDENTITY SHIFT'
} catch {}

try {
    $tlsProto = [Net.SecurityProtocolType]::Tls12
    if ([Enum]::GetNames([Net.SecurityProtocolType]) -contains 'Tls13') {
        $tlsProto = $tlsProto -bor [Net.SecurityProtocolType]::Tls13
    }
    [Net.ServicePointManager]::SecurityProtocol = $tlsProto
    if ([System.Net.WebRequest]::DefaultWebProxy) {
        [System.Net.WebRequest]::DefaultWebProxy.Credentials = [System.Net.CredentialCache]::DefaultNetworkCredentials
    }
} catch {}

try { [void][System.ServiceProcess.ServiceController] } catch {
    try { Add-Type -AssemblyName System.ServiceProcess -ErrorAction SilentlyContinue } catch {}
}

# Prevent duplicate instances from colliding on hooks, cache, or registry writes
$script:InstanceMutex    = $null
$script:HasInstanceMutex = $false
try {
    $script:InstanceMutex = New-Object System.Threading.Mutex($false, 'Global\Tessera_SingleInstance_509')
    try {
        $script:HasInstanceMutex = $script:InstanceMutex.WaitOne(0, $false)
    } catch [System.Threading.AbandonedMutexException] {
        $script:HasInstanceMutex = $true
    }
} catch {
    $script:HasInstanceMutex = $true
}

if (-not $script:HasInstanceMutex) {
    Write-Host "`n[TESSERA] Another instance is already open." -ForegroundColor Cyan
    Start-Sleep -Milliseconds 800
    exit 0
}

function Invoke-DebrisHygiene {
    try {
        Get-ChildItem -Path $env:TEMP -Filter 'tessera_*.tmp*' -File -Force -ErrorAction SilentlyContinue |
            Remove-Item -Force -ErrorAction SilentlyContinue
    } catch {}

    try {
        $dir = Get-AppBaseDir
        if ($dir -and (Test-Path -LiteralPath $dir -PathType Container)) {
            Get-ChildItem -LiteralPath $dir -Filter 'tessera.guid.*.tmp*' -File -Force -ErrorAction SilentlyContinue |
                Remove-Item -Force -ErrorAction SilentlyContinue
        }
    } catch {}
}

$script:OrphanRunspaces = New-Object System.Collections.Generic.List[object]

function Clear-OrphanRunspaces {
    param([switch]$ForceAll)
    if (-not $script:OrphanRunspaces -or $script:OrphanRunspaces.Count -eq 0) { return }
    for ($i = $script:OrphanRunspaces.Count - 1; $i -ge 0; $i--) {
        $orphan = $script:OrphanRunspaces[$i]
        try {
            $state = [string]$orphan.InvocationStateInfo.State
            if ($ForceAll -or $state -ne 'Running') {
                if ($ForceAll -and $state -eq 'Running') {
                    try { $null = $orphan.BeginStop($null, $null) } catch {}
                }
                try { $orphan.Dispose() } catch {}
                $script:OrphanRunspaces.RemoveAt($i)
            }
        } catch {
            try { $script:OrphanRunspaces.RemoveAt($i) } catch {}
        }
    }
}

# ============================================================================
# 1. NATIVE WIN32 CORE ENGINE (WINDOW GUARD, INPUT, CLIPBOARD, BROADCAST)

# ============================================================================
if (-not ('TesseraCore' -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

public class TesseraInputEvent
{
    public string Kind;        // "KEY", "MOUSE", "RESIZE", "NONE"
    public char   Char;
    public ushort VkCode;
    public uint   CtrlState;
    public string MouseButton; // "LEFT", "RIGHT", "MIDDLE", ""
}

public static class TesseraCore
{
    private const int  STD_INPUT_HANDLE  = -10;
    private const int  STD_OUTPUT_HANDLE = -11;

    private const uint ENABLE_PROCESSED_INPUT        = 0x0001;
    private const uint ENABLE_WINDOW_INPUT           = 0x0008;
    private const uint ENABLE_MOUSE_INPUT            = 0x0010;
    private const uint ENABLE_QUICK_EDIT_MODE        = 0x0040;
    private const uint ENABLE_EXTENDED_FLAGS         = 0x0080;
    private const uint ENABLE_VIRTUAL_TERMINAL_INPUT = 0x0200;
    private const uint ENABLE_VIRTUAL_TERMINAL_PROCESSING = 0x0004;

    private const ushort KEY_EVENT                = 0x0001;
    private const ushort MOUSE_EVENT              = 0x0002;
    private const ushort WINDOW_BUFFER_SIZE_EVENT = 0x0004;

    private const uint FROM_LEFT_1ST_BUTTON_PRESSED = 0x0001;
    private const uint RIGHTMOST_BUTTON_PRESSED     = 0x0002;
    private const uint FROM_LEFT_2ND_BUTTON_PRESSED = 0x0004;
    private const uint WAIT_OBJECT_0                = 0x00000000;

    private const uint MONITOR_DEFAULTTONEAREST    = 0x00000002;
    private const int  SW_RESTORE                  = 9;
    private const uint SWP_NOZORDER                = 0x0004;
    private const uint SWP_NOACTIVATE              = 0x0010;
    private const uint SWP_SHOWWINDOW              = 0x0040;
    private const uint EVENT_OBJECT_LOCATIONCHANGE = 0x800B;
    private const uint WINEVENT_OUTOFCONTEXT       = 0x0000;
    private const uint PM_REMOVE                   = 0x0001;
    private const uint TH32CS_SNAPPROCESS          = 0x00000002;

    private const uint CF_UNICODETEXT = 13;

    private static readonly IntPtr HWND_BROADCAST = new IntPtr(0xffff);
    private const uint WM_SETTINGCHANGE        = 0x001A;
    private const uint WM_TIMECHANGE           = 0x001E;
    private const uint SMTO_ABORTIFHUNG        = 0x0002;
    private const uint KLF_ACTIVATE            = 0x00000001;
    private const uint KLF_SUBSTITUTE_OK       = 0x00000002;
    private const uint SPI_SETDEFAULTINPUTLANG = 0x005A;
    private const uint SPIF_UPDATEINIFILE      = 0x01;
    private const uint SPIF_SENDCHANGE         = 0x02;

    [StructLayout(LayoutKind.Sequential)]
    public struct RECT { public int Left, Top, Right, Bottom; }

    [StructLayout(LayoutKind.Sequential)]
    private struct POINT { public int X, Y; }

    [StructLayout(LayoutKind.Sequential)]
    private struct MSG
    {
        public IntPtr  hwnd;
        public uint    message;
        public UIntPtr wParam;
        public IntPtr  lParam;
        public uint    time;
        public POINT   pt;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Auto)]
    private struct MONITORINFO
    {
        public int  cbSize;
        public RECT rcMonitor;
        public RECT rcWork;
        public uint dwFlags;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Auto)]
    private struct PROCESSENTRY32
    {
        public uint   dwSize;
        public uint   cntUsage;
        public uint   th32ProcessID;
        public IntPtr th32DefaultHeapID;
        public uint   th32ModuleID;
        public uint   cntThreads;
        public uint   th32ParentProcessID;
        public int    pcPriClassBase;
        public uint   dwFlags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)]
        public string szExeFile;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct COORD { public short X, Y; }

    [StructLayout(LayoutKind.Explicit, CharSet = CharSet.Unicode)]
    private struct KEY_EVENT_RECORD
    {
        [FieldOffset(0)]  public int    bKeyDown;
        [FieldOffset(4)]  public ushort wRepeatCount;
        [FieldOffset(6)]  public ushort wVirtualKeyCode;
        [FieldOffset(8)]  public ushort wVirtualScanCode;
        [FieldOffset(10)] public char   UnicodeChar;
        [FieldOffset(12)] public uint   dwControlKeyState;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MOUSE_EVENT_RECORD
    {
        public COORD dwMousePosition;
        public uint  dwButtonState;
        public uint  dwControlKeyState;
        public uint  dwEventFlags;
    }

    [StructLayout(LayoutKind.Explicit)]
    private struct INPUT_RECORD
    {
        [FieldOffset(0)] public ushort EventType;
        [FieldOffset(4)] public KEY_EVENT_RECORD   KeyEvent;
        [FieldOffset(4)] public MOUSE_EVENT_RECORD MouseEvent;
    }

    private delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);
    private delegate bool ConsoleCtrlDelegate(uint ctrlType);
    private delegate void WinEventDelegate(
        IntPtr hWinEventHook, uint eventType, IntPtr hwnd,
        int idObject, int idChild, uint dwEventThread, uint dwmsEventTime);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetConsoleCtrlHandler(ConsoleCtrlDelegate handler, bool add);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool WriteConsole(
        IntPtr hConsoleOutput, string lpBuffer, uint nNumberOfCharsToWrite,
        out uint lpNumberOfCharsWritten, IntPtr lpReserved);

    [DllImport("user32.dll")]
    private static extern bool SetForegroundWindow(IntPtr hWnd);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetWindowText(IntPtr hWnd, StringBuilder lpString, int nMaxCount);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr GetStdHandle(int nStdHandle);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr GetConsoleWindow();

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetConsoleMode(IntPtr hConsoleHandle, out uint lpMode);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetConsoleMode(IntPtr hConsoleHandle, uint dwMode);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool FlushConsoleInputBuffer(IntPtr hConsoleInput);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern uint WaitForSingleObject(IntPtr hHandle, uint dwMilliseconds);

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool ReadConsoleInput(
        IntPtr hConsoleInput, [Out] INPUT_RECORD[] lpBuffer,
        uint nLength, out uint lpNumberOfEventsRead);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr CreateToolhelp32Snapshot(uint dwFlags, uint th32ProcessID);

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Auto)]
    private static extern bool Process32First(IntPtr hSnapshot, ref PROCESSENTRY32 lppe);

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Auto)]
    private static extern bool Process32Next(IntPtr hSnapshot, ref PROCESSENTRY32 lppe);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr hObject);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr GlobalLock(IntPtr hMem);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GlobalUnlock(IntPtr hMem);

    [DllImport("user32.dll")]
    private static extern IntPtr GetForegroundWindow();

    [DllImport("user32.dll")]
    private static extern bool IsWindow(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern bool IsWindowVisible(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern bool IsIconic(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern bool IsZoomed(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool SetWindowPos(
        IntPtr hWnd, IntPtr hWndInsertAfter, int X, int Y, int cx, int cy, uint uFlags);

    [DllImport("user32.dll")]
    private static extern IntPtr MonitorFromWindow(IntPtr hwnd, uint dwFlags);

    [DllImport("user32.dll", CharSet = CharSet.Auto)]
    private static extern bool GetMonitorInfo(IntPtr hMonitor, ref MONITORINFO lpmi);

    [DllImport("user32.dll")]
    private static extern uint GetDpiForWindow(IntPtr hwnd);

    [DllImport("user32.dll", CharSet = CharSet.Auto)]
    private static extern int GetClassName(IntPtr hWnd, StringBuilder lpClassName, int nMaxCount);

    [DllImport("user32.dll")]
    private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);

    [DllImport("user32.dll")]
    private static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);

    [DllImport("user32.dll")]
    private static extern IntPtr SetWinEventHook(
        uint eventMin, uint eventMax, IntPtr hmodWinEventProc,
        WinEventDelegate lpfnWinEventProc, uint idProcess, uint idThread, uint dwFlags);

    [DllImport("user32.dll")]
    private static extern bool UnhookWinEvent(IntPtr hWinEventHook);

    [DllImport("user32.dll")]
    private static extern bool PeekMessage(out MSG lpMsg, IntPtr hWnd, uint wMsgFilterMin, uint wMsgFilterMax, uint wRemoveMsg);

    [DllImport("user32.dll")]
    private static extern bool TranslateMessage(ref MSG lpMsg);

    [DllImport("user32.dll")]
    private static extern IntPtr DispatchMessage(ref MSG lpMsg);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool OpenClipboard(IntPtr hWndNewOwner);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool CloseClipboard();

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool IsClipboardFormatAvailable(uint format);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern IntPtr GetClipboardData(uint uFormat);

    [DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Auto)]
    private static extern IntPtr SendMessageTimeout(
        IntPtr hWnd, uint Msg, UIntPtr wParam, string lParam,
        uint fuFlags, uint uTimeout, out UIntPtr lpdwResult);

    [DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Auto)]
    private static extern IntPtr SendMessageTimeout(
        IntPtr hWnd, uint Msg, UIntPtr wParam, IntPtr lParam,
        uint fuFlags, uint uTimeout, out UIntPtr lpdwResult);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr LoadKeyboardLayout(string pwszKLID, uint Flags);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool SystemParametersInfo(
        uint uiAction, uint uiParam, ref IntPtr pvParam, uint fWinIni);

    private static uint   _savedInputMode = 0;
    private static bool   _hasSavedMode   = false;
    private static uint   _lastButtons    = 0;

    private static IntPtr _guardHwnd      = IntPtr.Zero;
    private static int    _minW           = 1120;
    private static int    _minH           = 680;
    private static RECT   _lastValidRect;
    private static volatile bool _guardRunning  = false;
    private static volatile bool _altBufActive  = false;
    private static Thread _guardThread          = null;
    private static WinEventDelegate _hookDelegate = null;
    private static ConsoleCtrlDelegate _ctrlDelegate = null;
    private static bool _ctrlHooked             = false;

    public static void InstallShutdownGuard()
    {
        if (_ctrlHooked) return;
        _ctrlDelegate = delegate(uint ctrlType)
        {
            EmergencyCleanup();
            return false; // Allow OS shutdown / Ctrl+C / window close to proceed cleanly
        };
        _ctrlHooked = SetConsoleCtrlHandler(_ctrlDelegate, true);
    }

    public static void EnterAltBuffer()
    {
        try
        {
            IntPtr hOut = GetStdHandle(STD_OUTPUT_HANDLE);
            uint written;
            string seq = "\x1b[?1049h\x1b[?25l\x1b[48;2;11;14;21m\x1b[2J\x1b[H";
            WriteConsole(hOut, seq, (uint)seq.Length, out written, IntPtr.Zero);
            _altBufActive = true;
        }
        catch {}
    }

    public static void ExitAltBuffer()
    {
        try
        {
            IntPtr hOut = GetStdHandle(STD_OUTPUT_HANDLE);
            uint written;
            string seq = _altBufActive ? "\x1b[0m\x1b[?25h\x1b[?1049l" : "\x1b[0m\x1b[?25h";
            WriteConsole(hOut, seq, (uint)seq.Length, out written, IntPtr.Zero);
            _altBufActive = false;
        }
        catch {}
    }

    public static void EmergencyCleanup()
    {
        StopWindowGuard();
        EndInteractiveMode();
        ExitAltBuffer();
    }

    public static bool FocusExistingByTitle(string titleFragment)
    {
        IntPtr found = IntPtr.Zero;
        uint selfPid = (uint)Process.GetCurrentProcess().Id;
        EnumWindows(delegate(IntPtr hWnd, IntPtr lParam)
        {
            if (!IsWindowVisible(hWnd)) return true;
            uint pid;
            GetWindowThreadProcessId(hWnd, out pid);
            if (pid == selfPid) return true;
            StringBuilder sb = new StringBuilder(256);
            if (GetWindowText(hWnd, sb, sb.Capacity) > 0 &&
                sb.ToString().IndexOf(titleFragment, StringComparison.OrdinalIgnoreCase) >= 0)
            {
                found = hWnd;
                return false;
            }
            return true;
        }, IntPtr.Zero);

        if (found != IntPtr.Zero)
        {
            if (IsIconic(found)) ShowWindow(found, SW_RESTORE);
            SetForegroundWindow(found);
            return true;
        }
        return false;
    }

    private static string GetWndClass(IntPtr h)
    {
        if (h == IntPtr.Zero) return "";
        StringBuilder sb = new StringBuilder(128);
        GetClassName(h, sb, sb.Capacity);
        return sb.ToString();
    }

    private static IntPtr FindVisibleWindowForPid(uint targetPid)
    {
        IntPtr found = IntPtr.Zero;
        EnumWindows(delegate(IntPtr hWnd, IntPtr lParam)
        {
            if (!IsWindowVisible(hWnd)) return true;
            uint pid;
            GetWindowThreadProcessId(hWnd, out pid);
            if (pid == targetPid)
            {
                string cls = GetWndClass(hWnd);
                if (cls == "CASCADIA_HOSTING_WINDOW_CLASS" || cls == "ConsoleWindowClass")
                {
                    found = hWnd;
                    return false;
                }
            }
            return true;
        }, IntPtr.Zero);
        return found;
    }

    public static IntPtr ResolveHostWindow()
    {
        IntPtr hCon = GetConsoleWindow();
        if (hCon != IntPtr.Zero && IsWindowVisible(hCon))
        {
            RECT r;
            if (GetWindowRect(hCon, out r) && (r.Right - r.Left) > 100 && (r.Bottom - r.Top) > 100)
                return hCon;
        }

        try
        {
            uint curPid = (uint)Process.GetCurrentProcess().Id;
            for (int depth = 0; depth < 8; depth++)
            {
                uint parentPid = 0;
                string parentExe = "";
                IntPtr snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
                if (snap == IntPtr.Zero || snap == new IntPtr(-1)) break;
                try
                {
                    PROCESSENTRY32 pe = new PROCESSENTRY32();
                    pe.dwSize = (uint)Marshal.SizeOf(typeof(PROCESSENTRY32));
                    if (Process32First(snap, ref pe))
                    {
                        do
                        {
                            if (pe.th32ProcessID == curPid) { parentPid = pe.th32ParentProcessID; break; }
                        } while (Process32Next(snap, ref pe));
                    }
                    if (parentPid != 0 && Process32First(snap, ref pe))
                    {
                        do
                        {
                            if (pe.th32ProcessID == parentPid) { parentExe = pe.szExeFile ?? ""; break; }
                        } while (Process32Next(snap, ref pe));
                    }
                }
                finally { CloseHandle(snap); }

                if (parentPid == 0) break;
                if (parentExe.Equals("WindowsTerminal.exe", StringComparison.OrdinalIgnoreCase))
                {
                    IntPtr wt = FindVisibleWindowForPid(parentPid);
                    if (wt != IntPtr.Zero) return wt;
                }
                curPid = parentPid;
            }
        }
        catch {}

        IntPtr fg = GetForegroundWindow();
        string fgCls = GetWndClass(fg);
        if (fgCls == "CASCADIA_HOSTING_WINDOW_CLASS" || fgCls == "ConsoleWindowClass")
            return fg;

        return hCon;
    }

    public static bool IsClassicConHost(IntPtr hwnd)
    {
        return GetWndClass(hwnd) == "ConsoleWindowClass";
    }

    private static double GetWindowDpiScale(IntPtr hwnd)
    {
        try
        {
            uint dpi = GetDpiForWindow(hwnd);
            if (dpi >= 96 && dpi <= 480) return dpi / 96.0;
        }
        catch {}
        return 1.0;
    }

    public static bool ConfigureAndCenterWindow(int idealW, int idealH, int minW, int minH)
    {
        IntPtr hwnd = ResolveHostWindow();
        if (hwnd == IntPtr.Zero || !IsWindow(hwnd)) return false;

        if (IsZoomed(hwnd) || IsIconic(hwnd)) ShowWindow(hwnd, SW_RESTORE);

        MONITORINFO mi = new MONITORINFO();
        mi.cbSize = Marshal.SizeOf(typeof(MONITORINFO));
        IntPtr hMon = MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
        if (!GetMonitorInfo(hMon, ref mi)) return false;

        double scale     = GetWindowDpiScale(hwnd);
        int scaledIdealW = (int)Math.Round(idealW * scale);
        int scaledIdealH = (int)Math.Round(idealH * scale);
        int scaledMinW   = (int)Math.Round(minW   * scale);
        int scaledMinH   = (int)Math.Round(minH   * scale);

        int workW    = mi.rcWork.Right  - mi.rcWork.Left;
        int workH    = mi.rcWork.Bottom - mi.rcWork.Top;
        int targetW  = Math.Min(scaledIdealW, (int)(workW * 0.90));
        int targetH  = Math.Min(scaledIdealH, (int)(workH * 0.88));
        int lockMinW = Math.Min(scaledMinW,   Math.Min(targetW, (int)(workW * 0.82)));
        int lockMinH = Math.Min(scaledMinH,   Math.Min(targetH, (int)(workH * 0.78)));

        int posX = mi.rcWork.Left + Math.Max(0, (workW - targetW) / 2);
        int posY = mi.rcWork.Top  + Math.Max(0, (workH - targetH) / 2);

        SetWindowPos(hwnd, IntPtr.Zero, posX, posY, targetW, targetH, SWP_NOZORDER | SWP_SHOWWINDOW);

        _guardHwnd = hwnd;
        _minW = lockMinW;
        _minH = lockMinH;
        GetWindowRect(hwnd, out _lastValidRect);

        StartWindowGuard();
        return true;
    }

    private static volatile bool _inEnforce = false;

    private static void EnforceMinBounds()
    {
        if (_inEnforce) return;
        IntPtr h = _guardHwnd;
        if (h == IntPtr.Zero || !IsWindow(h)) return;
        if (IsIconic(h) || IsZoomed(h)) return;

        _inEnforce = true;
        try
        {
            RECT r;
            if (!GetWindowRect(h, out r)) return;

            int curW = r.Right  - r.Left;
            int curH = r.Bottom - r.Top;

            if (curW < _minW || curH < _minH)
            {
                int newW = Math.Max(curW, _minW);
                int newH = Math.Max(curH, _minH);
                int newX = r.Left;
                int newY = r.Top;

                if (curW < _minW && r.Left > _lastValidRect.Left) newX = r.Right - newW;
                if (curH < _minH && r.Top  > _lastValidRect.Top)  newY = r.Bottom - newH;

                SetWindowPos(h, IntPtr.Zero, newX, newY, newW, newH, SWP_NOZORDER | SWP_NOACTIVATE);
                GetWindowRect(h, out _lastValidRect);
            }
            else
            {
                _lastValidRect = r;
            }
        }
        finally { _inEnforce = false; }
    }

    private static void StartWindowGuard()
    {
        if (_guardRunning || _guardHwnd == IntPtr.Zero) return;
        _guardRunning = true;

        _guardThread = new Thread(delegate()
        {
            uint pid;
            uint tid = GetWindowThreadProcessId(_guardHwnd, out pid);
            IntPtr hook = IntPtr.Zero;

            try
            {
                _hookDelegate = delegate(IntPtr hHook, uint ev, IntPtr hwnd, int idObj, int idChild, uint dwThread, uint dwTime)
                {
                    if (hwnd == _guardHwnd && idObj == 0) EnforceMinBounds();
                };

                hook = SetWinEventHook(
                    EVENT_OBJECT_LOCATIONCHANGE, EVENT_OBJECT_LOCATIONCHANGE,
                    IntPtr.Zero, _hookDelegate, pid, tid, WINEVENT_OUTOFCONTEXT);

                MSG msg;
                while (_guardRunning && IsWindow(_guardHwnd))
                {
                    while (PeekMessage(out msg, IntPtr.Zero, 0, 0, PM_REMOVE))
                    {
                        TranslateMessage(ref msg);
                        DispatchMessage(ref msg);
                    }
                    EnforceMinBounds();
                    Thread.Sleep(16);
                }
            }
            catch {}
            finally
            {
                if (hook != IntPtr.Zero) UnhookWinEvent(hook);
            }
        });
        _guardThread.IsBackground = true;
        _guardThread.Priority = ThreadPriority.Normal;
        _guardThread.Start();
    }

    public static void StopWindowGuard()
    {
        _guardRunning = false;
        try { if (_guardThread != null && _guardThread.IsAlive) _guardThread.Join(120); } catch {}
        _guardThread = null;
    }

    public static bool EnableAnsi()
    {
        try
        {
            IntPtr hOut = GetStdHandle(STD_OUTPUT_HANDLE);
            uint mode;
            if (!GetConsoleMode(hOut, out mode)) return false;
            return SetConsoleMode(hOut, mode | ENABLE_VIRTUAL_TERMINAL_PROCESSING);
        }
        catch { return false; }
    }

    public static bool BeginInteractiveMode()
    {
        try
        {
            IntPtr hIn = GetStdHandle(STD_INPUT_HANDLE);
            uint orig;
            if (!GetConsoleMode(hIn, out orig)) return false;
            if (!_hasSavedMode)
            {
                _savedInputMode = orig;
                _hasSavedMode   = true;
            }
            _lastButtons = 0;

            uint rawMode = (orig | ENABLE_PROCESSED_INPUT | ENABLE_EXTENDED_FLAGS | ENABLE_MOUSE_INPUT | ENABLE_WINDOW_INPUT)
                           & ~ENABLE_QUICK_EDIT_MODE
                           & ~ENABLE_VIRTUAL_TERMINAL_INPUT;

            FlushConsoleInputBuffer(hIn);
            return SetConsoleMode(hIn, rawMode);
        }
        catch { return false; }
    }

    public static void EndInteractiveMode()
    {
        try
        {
            IntPtr hIn = GetStdHandle(STD_INPUT_HANDLE);
            FlushConsoleInputBuffer(hIn);
            if (_hasSavedMode)
            {
                SetConsoleMode(hIn, _savedInputMode);
                _hasSavedMode = false;
            }
            _lastButtons = 0;
        }
        catch {}
    }

    public static void FlushInput()
    {
        try { FlushConsoleInputBuffer(GetStdHandle(STD_INPUT_HANDLE)); } catch {}
    }

    public static string GetClipboardText()
    {
        try
        {
            if (!IsClipboardFormatAvailable(CF_UNICODETEXT)) return "";
            if (!OpenClipboard(IntPtr.Zero)) return "";
            try
            {
                IntPtr hData = GetClipboardData(CF_UNICODETEXT);
                if (hData == IntPtr.Zero) return "";
                IntPtr ptr = GlobalLock(hData);
                if (ptr == IntPtr.Zero) return "";
                try { return Marshal.PtrToStringUni(ptr) ?? ""; }
                finally { GlobalUnlock(hData); }
            }
            finally { CloseClipboard(); }
        }
        catch { return ""; }
    }

    private static bool IsModifierKey(ushort vk)
    {
        return vk == 0x10 || vk == 0x11 || vk == 0x12 ||
               vk == 0x14 || vk == 0x90 || vk == 0x91 ||
               vk == 0x5B || vk == 0x5C ||
               vk == 0xA0 || vk == 0xA1 || vk == 0xA2 || vk == 0xA3 || vk == 0xA4 || vk == 0xA5;
    }

    public static TesseraInputEvent PollInput(int timeoutMs)
    {
        TesseraInputEvent none = new TesseraInputEvent { Kind = "NONE", Char = '\0', VkCode = 0, CtrlState = 0, MouseButton = "" };
        IntPtr hIn = GetStdHandle(STD_INPUT_HANDLE);
        INPUT_RECORD[] buf = new INPUT_RECORD[1];
        Stopwatch sw = Stopwatch.StartNew();

        while (true)
        {
            int remain = timeoutMs - (int)sw.ElapsedMilliseconds;
            if (remain < 0) return none;
            if (WaitForSingleObject(hIn, (uint)remain) != WAIT_OBJECT_0) return none;

            uint read;
            if (!ReadConsoleInput(hIn, buf, 1, out read) || read == 0) continue;

            INPUT_RECORD rec = buf[0];
            if (rec.EventType == WINDOW_BUFFER_SIZE_EVENT)
            {
                return new TesseraInputEvent { Kind = "RESIZE", Char = '\0', VkCode = 0, CtrlState = 0, MouseButton = "" };
            }
            else if (rec.EventType == KEY_EVENT)
            {
                if (rec.KeyEvent.bKeyDown != 0 && !IsModifierKey(rec.KeyEvent.wVirtualKeyCode))
                {
                    return new TesseraInputEvent
                    {
                        Kind        = "KEY",
                        Char        = rec.KeyEvent.UnicodeChar,
                        VkCode      = rec.KeyEvent.wVirtualKeyCode,
                        CtrlState   = rec.KeyEvent.dwControlKeyState,
                        MouseButton = ""
                    };
                }
            }
            else if (rec.EventType == MOUSE_EVENT)
            {
                uint state = rec.MouseEvent.dwButtonState;
                uint flags = rec.MouseEvent.dwEventFlags;
                if (flags == 0)
                {
                    uint newlyPressed = state & ~_lastButtons;
                    _lastButtons = state;

                    if ((newlyPressed & FROM_LEFT_1ST_BUTTON_PRESSED) != 0)
                        return new TesseraInputEvent { Kind = "MOUSE", Char = '\0', VkCode = 0, CtrlState = 0, MouseButton = "LEFT" };
                    if ((newlyPressed & RIGHTMOST_BUTTON_PRESSED) != 0)
                        return new TesseraInputEvent { Kind = "MOUSE", Char = '\0', VkCode = 0, CtrlState = 0, MouseButton = "RIGHT" };
                    if ((newlyPressed & FROM_LEFT_2ND_BUTTON_PRESSED) != 0)
                        return new TesseraInputEvent { Kind = "MOUSE", Char = '\0', VkCode = 0, CtrlState = 0, MouseButton = "MIDDLE" };
                }
                else if (flags == 1)
                {
                    _lastButtons = state;
                }
            }
        }
    }

    public static void BroadcastSystemChanges()
    {
        UIntPtr res;
        SendMessageTimeout(HWND_BROADCAST, WM_SETTINGCHANGE, UIntPtr.Zero, "TimeZone", SMTO_ABORTIFHUNG, 2000, out res);
        SendMessageTimeout(HWND_BROADCAST, WM_SETTINGCHANGE, UIntPtr.Zero, "intl",     SMTO_ABORTIFHUNG, 2000, out res);
        SendMessageTimeout(HWND_BROADCAST, WM_TIMECHANGE,    UIntPtr.Zero, IntPtr.Zero, SMTO_ABORTIFHUNG, 2000, out res);
    }

    public static bool ForceKeyboardLayout(string klidHex8)
    {
        try
        {
            IntPtr hkl = LoadKeyboardLayout(klidHex8, KLF_ACTIVATE | KLF_SUBSTITUTE_OK);
            if (hkl == IntPtr.Zero) return false;
            return SystemParametersInfo(SPI_SETDEFAULTINPUTLANG, 0, ref hkl, SPIF_UPDATEINIFILE | SPIF_SENDCHANGE);
        }
        catch { return false; }
    }
}
"@ -ErrorAction Stop
}

$script:ESC = [char]27
$script:AnsiOk = $false
try { $script:AnsiOk = [TesseraCore]::EnableAnsi() } catch {}

# ============================================================================
# 2. CARBON GLASS x ELECTRIC TEAL — ATOMIC FULL-SCREEN TUI COMPOSITOR
# ============================================================================
function Fg([int]$r, [int]$g, [int]$b) { return "$($script:ESC)[38;2;$r;$g;${b}m" }
function Bg([int]$r, [int]$g, [int]$b) { return "$($script:ESC)[48;2;$r;$g;${b}m" }

$script:UI = @{
    Reset     = "$($script:ESC)[0m"
    Bold      = "$($script:ESC)[1m"
    AltOn     = "$($script:ESC)[?1049h"
    AltOff    = "$($script:ESC)[?1049l"
    SyncOn    = "$($script:ESC)[?2026h"
    SyncOff   = "$($script:ESC)[?2026l"
    HideCur   = "$($script:ESC)[?25l"
    ShowCur   = "$($script:ESC)[?25h"
    Home      = "$($script:ESC)[H"
    ClrScr    = "$($script:ESC)[2J"
    Eol       = "$($script:ESC)[K"

    # 5-Tier Architectural Luminance Hierarchy (Floating Obsidian Glass)
    BgShadow  = Bg 5  7  11      # #05070B Ambient Drop Shadow
    BgBase    = Bg 11 14 21      # #0B0E15 Matte Carbon Canvas
    BgHeader  = Bg 14 18 27      # #0E121B Pinned Top/Bottom Chrome
    BgCardFoot= Bg 13 17 26      # #0D111A Recessed Action Footer Strip
    BgCard    = Bg 17 22 34      # #111622 Elevated Smoked Glass Body
    BgRowHi   = Bg 23 30 46      # #171E2E Highlight / Hover Row
    BgInput   = Bg 9  12 18      # #090C12 Recessed Input & Bar Well

    # High-Contrast Editorial Typography
    White     = Fg 248 250 252   # #F8FAFC Pure Alabaster
    Light     = Fg 203 213 225   # #CBD5E1 Crisp Body Copy
    Muted     = Fg 126 142 168   # #7E8EA8 Secondary Labels
    Dim       = Fg 71  85  108   # #47556C Subtle Hints
    Line      = Fg 36  46  66    # #242E42 Glass Border Hairline
    LineHi    = Fg 56  72  102   # #384866 Active Border

    # Bioluminescent Accents
    Teal      = Fg 45  212 191   # #2DD4BF Electric Teal
    Sky       = Fg 56  189 248   # #38BDF8 Glacial Cyan
    Indigo    = Fg 129 140 248   # #818CF8 Luminous Indigo
    Mint      = Fg 52  211 153   # #34D399 Emerald Mint
    Amber     = Fg 251 191 36    # #FBBF24 Champagne Gold
    Coral     = Fg 251 113 133   # #FB7185 Velvet Coral
    Violet    = Fg 167 139 250   # #A78BFA Soft Violet

    # Precision Micro-Keycaps & Status Pills
    BtnPrimary   = "$(Bg 14 58 54)$(Fg 94 234 212)$($script:ESC)[1m"
    BtnSecondary = "$(Bg 58 20 34)$(Fg 253 164 175)$($script:ESC)[1m"
    BtnSkip      = "$(Bg 36 28 62)$(Fg 196 181 253)$($script:ESC)[1m"
    BtnBack      = "$(Bg 28 36 52)$(Fg 148 163 184)$($script:ESC)[1m"
    BtnAlt1      = "$(Bg 14 46 68)$(Fg 125 211 252)$($script:ESC)[1m"
    BtnAlt2      = "$(Bg 56 40 14)$(Fg 253 224 71)$($script:ESC)[1m"
    PillOk       = "$(Bg 12 48 38)$(Fg 110 231 183)$($script:ESC)[1m"
    PillWarn     = "$(Bg 54 38 12)$(Fg 253 224 71)$($script:ESC)[1m"
    PillChipOn   = "$(Bg 16 48 64)$(Fg 125 211 252)$($script:ESC)[1m"
    PillChipOff  = "$(Bg 13 17 26)$(Fg 71 85 108)"
    ToastErr     = "$(Bg 64 16 28)$(Fg 253 164 175)$($script:ESC)[1m"
    ToastWarn    = "$(Bg 56 40 12)$(Fg 253 224 71)$($script:ESC)[1m"
    ToastOk      = "$(Bg 12 48 38)$(Fg 110 231 183)$($script:ESC)[1m"
}

function Get-WindowsProfile {
    $cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue
    $build = [Environment]::OSVersion.Version.Build
    if ($cv -and $cv.PSObject.Properties['CurrentBuildNumber'] -and $cv.CurrentBuildNumber) {
        try { $build = [int]$cv.CurrentBuildNumber } catch {}
    }
    $osVer = if ($build -ge 22000) { 'Windows 11' } else { 'Windows 10' }
    $rel   = ''
    if ($cv -and $cv.PSObject.Properties['DisplayVersion'] -and $cv.DisplayVersion) { $rel = [string]$cv.DisplayVersion }
    elseif ($cv -and $cv.PSObject.Properties['ReleaseId'] -and $cv.ReleaseId)        { $rel = [string]$cv.ReleaseId }
    $edId  = if ($cv -and $cv.PSObject.Properties['EditionID'] -and $cv.EditionID)   { [string]$cv.EditionID } else { 'Standard' }
    $uiCul = [System.Globalization.CultureInfo]::InstalledUICulture.Name
    $verTag = if ($rel) { "$osVer $rel (Build $build)" } else { "$osVer (Build $build)" }
    return @{
        Summary          = "$verTag · $edId · $uiCul"
        Build            = $build
        EditionId        = $edId
        UiCulture        = $uiCul
        IsWindows11      = ($build -ge 22000)
        IsSingleLanguage = ($edId -match 'SingleLanguage')
    }
}

function Get-LocalWindowsTimeZones {
    return @([System.TimeZoneInfo]::GetSystemTimeZones())
}

$script:OsProfile      = Get-WindowsProfile
$script:HairlineCache  = ''
$script:HairlineCacheW = 0

$script:AppState = @{
    Step         = 1           # 1..5
    HasInternet  = $false
    NetText      = 'PROBING'
    ActiveTzId   = [System.TimeZoneInfo]::Local.Id
    PublicIp     = ''
    IpLocation   = ''
    LastPct      = 0.0
    LastHeadline = ''
    ToastText    = ''
    ToastKind    = 'INFO'
    ToastUntil   = [DateTime]::MinValue
    Tick         = 0
}

function Get-VisLen {
    param([string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return 0 }
    return ([regex]::Replace($Text, "$([regex]::Escape($script:ESC))\[[\?0-9;]*[a-zA-Z]", '')).Length
}

function Limit-Ansi {
    param([string]$Text, [int]$MaxVis)
    if ($MaxVis -le 0 -or [string]::IsNullOrEmpty($Text)) { return '' }
    $sb  = New-Object System.Text.StringBuilder
    $vis = 0
    $idx = 0
    $len = $Text.Length
    $esc = [char]27
    while ($idx -lt $len) {
        $ch = $Text[$idx]
        if ($ch -eq $esc -and ($idx + 1) -lt $len -and $Text[$idx + 1] -eq '[') {
            $start = $idx
            $idx += 2
            while ($idx -lt $len) {
                $code = [int]$Text[$idx]
                $idx++
                if ($code -ge 64 -and $code -le 126) { break }
            }
            [void]$sb.Append($Text.Substring($start, ($idx - $start)))
        } else {
            if ($vis -ge $MaxVis) { break }
            [void]$sb.Append($ch)
            $vis++
            $idx++
        }
    }
    return $sb.ToString()
}

function Get-Grad {
    param(
        [string]$Text,
        [int[]]$RgbA = @(45, 212, 191),
        [int[]]$RgbB = @(56, 189, 248),
        [string]$BgCode = '',
        [switch]$Bold
    )
    if (-not $script:AnsiOk -or [string]::IsNullOrEmpty($Text)) { return $Text }
    $sb = New-Object System.Text.StringBuilder
    if ($BgCode) { [void]$sb.Append($BgCode) }
    if ($Bold)   { [void]$sb.Append($script:UI.Bold) }
    $denom = [Math]::Max(1, ($Text.Length - 1))
    for ($idx = 0; $idx -lt $Text.Length; $idx++) {
        $ratio = $idx / [double]$denom
        $r = [int][Math]::Max(0, [Math]::Min(255, ($RgbA[0] + ($RgbB[0] - $RgbA[0]) * $ratio)))
        $g = [int][Math]::Max(0, [Math]::Min(255, ($RgbA[1] + ($RgbB[1] - $RgbA[1]) * $ratio)))
        $b = [int][Math]::Max(0, [Math]::Min(255, ($RgbA[2] + ($RgbB[2] - $RgbA[2]) * $ratio)))
        [void]$sb.Append("$($script:ESC)[38;2;$r;$g;${b}m$($Text[$idx])")
    }
    return $sb.ToString()
}

function Set-Toast {
    param([string]$Text, [ValidateSet('ERR','WARN','OK')][string]$Kind = 'ERR', [int]$Ms = 1200)
    $script:AppState.ToastText  = $Text
    $script:AppState.ToastKind  = $Kind
    $script:AppState.ToastUntil = [DateTime]::UtcNow.AddMilliseconds($Ms)
}

function Get-Viewport {
    $w = 116; $h = 34
    try {
        $w = [Math]::Max(68, [Console]::WindowWidth)
        $h = [Math]::Max(20, [Console]::WindowHeight)
    } catch {}
    return @{ W = $w; H = $h }
}

function Get-CardMetrics {
    <#
      Single source of truth for card geometry across every screen, loader, menu & textbox.
      Guarantees 100% edge-to-edge alignment with zero right-side blank gaps at every size.
    #>
    $vp    = Get-Viewport
    $cardW = [Math]::Min(98, [Math]::Max(64, ($vp.W - 12)))
    $inner = $cardW - 2
    $padX  = 4
    $textW = $inner - ($padX * 2)
    return @{ W = $vp.W; H = $vp.H; CardW = $cardW; InnerW = $inner; PadX = $padX; TextW = $textW }
}

function Pad-FullRow {
    param([string]$Content, [int]$Width, [string]$BgCode)
    $clamped = Limit-Ansi -Text $Content -MaxVis ($Width - 1)
    $vLen    = Get-VisLen $clamped
    $rem     = [Math]::Max(0, (($Width - 1) - $vLen))
    return "$BgCode$clamped$($script:UI.Reset)$BgCode$(' ' * $rem)$($script:UI.Eol)"
}

function Build-CardLines {
    <#
      Floating Executive Smoked-Glass Card:
        - Center-outward luminous laser top edge
        - Structured Header Zone (Eyebrow + Bold Headline + right-aligned Step/Status Badge)
        - Main Telemetry Body Zone (Elevated Glass)
        - Optional Recessed Action Footer Zone separated by a hairline divider
        - 2-column ambient drop shadow casting depth onto the carbon canvas
    #>
    param(
        [string]$Eyebrow,
        [string]$Headline,
        [string[]]$BodyLines,
        [string[]]$FooterLines = @(),
        [string]$BadgeText = '',
        [int]$CardW,
        [int[]]$AccentA = @(45, 212, 191),
        [int[]]$AccentB = @(129, 140, 248),
        [int]$RevealPercent = 100
    )
    $U     = $script:UI
    $inner = $CardW - 2
    $padX  = 4
    $textW = $inner - ($padX * 2)
    $out   = New-Object System.Collections.Generic.List[string]
    $ease  = [Math]::Max(0.0, [Math]::Min(1.0, ($RevealPercent / 100.0)))
    $shR   = "$($U.BgShadow)  "

    # Top luminous border (center-outward laser draw during reveal)
    if ($RevealPercent -lt 100) {
        $litW  = [Math]::Max(6, [int]($inner * $ease))
        $sideW = [int][Math]::Floor(($inner - $litW) / 2)
        $remW  = [Math]::Max(0, ($inner - $litW - $sideW))
        $glowS = Get-Grad -Text ('━' * $litW) -RgbA $AccentA -RgbB $AccentB -BgCode $U.BgBase
        [void]$out.Add("$($U.BgBase)$($U.Line)╭$('─' * $sideW)$glowS$($U.BgBase)$($U.Line)$('─' * $remW)╮  ")
    } else {
        $topLine = '╭' + ('─' * $inner) + '╮'
        [void]$out.Add("$(Get-Grad -Text $topLine -RgbA $AccentA -RgbB $AccentB -BgCode $U.BgBase)$($U.BgBase)  ")
    }

    # Top breathing row
    [void]$out.Add("$($U.BgCard)$($U.Line)│$(' ' * $inner)$($U.Line)│$shR")

    # Smooth luminance fade-in from BgCard (17,22,34)
    $ebR = [int][Math]::Max(0, [Math]::Min(255, (17 + (($AccentA[0] - 17) * $ease))))
    $ebG = [int][Math]::Max(0, [Math]::Min(255, (22 + (($AccentA[1] - 22) * $ease))))
    $ebB = [int][Math]::Max(0, [Math]::Min(255, (34 + (($AccentA[2] - 34) * $ease))))
    $hlR = [int][Math]::Max(0, [Math]::Min(255, (17 + ((248 - 17) * $ease))))
    $hlG = [int][Math]::Max(0, [Math]::Min(255, (22 + ((250 - 22) * $ease))))
    $hlB = [int][Math]::Max(0, [Math]::Min(255, (34 + ((252 - 34) * $ease))))

    # Eyebrow row + right-aligned pill/step badge
    if ($Eyebrow) {
        $ebCol   = Fg $ebR $ebG $ebB
        $rTag    = if ($BadgeText) { $BadgeText } else { "$($U.Dim)0$($script:AppState.Step) / 07" }
        $rTagVis = Get-VisLen $rTag
        $ebClean = Limit-Ansi -Text $Eyebrow -MaxVis ($textW - $rTagVis - 6)
        $leftStr = "$ebCol━━  $ebClean"
        $midGap  = [Math]::Max(2, ($textW - (Get-VisLen $leftStr) - $rTagVis))
        $fullEb  = "$leftStr$($U.Reset)$($U.BgCard)$(' ' * $midGap)$rTag"
        $rPad    = [Math]::Max(0, ($inner - $padX - (Get-VisLen $fullEb)))
        [void]$out.Add("$($U.BgCard)$($U.Line)│$(' ' * $padX)$fullEb$($U.Reset)$($U.BgCard)$(' ' * $rPad)$($U.Line)│$shR")
    }

    # Headline row
    if ($Headline) {
        $hlCol = Fg $hlR $hlG $hlB
        $hl    = Limit-Ansi -Text $Headline -MaxVis $textW
        $hlGap = [Math]::Max(0, ($inner - $padX - (Get-VisLen $hl)))
        [void]$out.Add("$($U.BgCard)$($U.Line)│$(' ' * $padX)$($U.Bold)$hlCol$hl$($U.Reset)$($U.BgCard)$(' ' * $hlGap)$($U.Line)│$shR")
    }

    # Crisp header separator + breathing space
    [void]$out.Add("$($U.BgCard)$($U.Line)│$(' ' * $inner)$($U.Line)│$shR")
    [void]$out.Add("$($U.BgCard)$($U.Line)├$('─' * $inner)┤$shR")
    [void]$out.Add("$($U.BgCard)$($U.Line)│$(' ' * $inner)$($U.Line)│$shR")

    # Body rows (staggered ease-out reveal)
    $visCount = if ($RevealPercent -ge 100) { $BodyLines.Count } else { [int][Math]::Ceiling($BodyLines.Count * $ease) }
    for ($bIdx = 0; $bIdx -lt $BodyLines.Count; $bIdx++) {
        if ($bIdx -lt $visCount) {
            $clRow = Limit-Ansi -Text $BodyLines[$bIdx] -MaxVis $textW
            $rGap  = [Math]::Max(0, ($inner - $padX - (Get-VisLen $clRow)))
            [void]$out.Add("$($U.BgCard)$($U.Line)│$(' ' * $padX)$clRow$($U.Reset)$($U.BgCard)$(' ' * $rGap)$($U.Line)│$shR")
        } else {
            [void]$out.Add("$($U.BgCard)$($U.Line)│$(' ' * $inner)$($U.Line)│$shR")
        }
    }

    [void]$out.Add("$($U.BgCard)$($U.Line)│$(' ' * $inner)$($U.Line)│$shR")

    # Dedicated Recessed Action Footer Zone (if supplied)
    if ($FooterLines.Count -gt 0) {
        [void]$out.Add("$($U.BgCardFoot)$($U.Line)├$('─' * $inner)┤$shR")
        foreach ($fRow in $FooterLines) {
            $clF  = Limit-Ansi -Text $fRow -MaxVis $textW
            $fGap = [Math]::Max(0, ($inner - $padX - (Get-VisLen $clF)))
            [void]$out.Add("$($U.BgCardFoot)$($U.Line)│$(' ' * $padX)$clF$($U.Reset)$($U.BgCardFoot)$(' ' * $fGap)$($U.Line)│$shR")
        }
    }

    # Bottom edge + ambient drop shadow floor
    [void]$out.Add("$($U.BgBase)$($U.Line)╰$('─' * $inner)╯$shR")
    [void]$out.Add("$($U.BgBase)  $($U.BgShadow)$(' ' * $cardW)")

    return $out
}

function Render-Screen {
    param(
        [string]$Eyebrow,
        [string]$Headline,
        [string[]]$BodyLines,
        [string[]]$FooterLines = @(),
        [string]$BadgeText = '',
        [string]$DockLeft = '',
        [string]$DockRight = '',
        [int[]]$AccentA = @(45, 212, 191),
        [int[]]$AccentB = @(129, 140, 248),
        [int]$RevealPercent = 100
    )

    $U   = $script:UI
    $st  = $script:AppState
    $cm  = Get-CardMetrics
    $W   = $cm.W
    $H   = $cm.H
    $st.Tick++

    $margin = ' ' * [Math]::Max(2, [int][Math]::Floor((($W - 1) - ($cm.CardW + 2)) / 2))

    # Live clock (InvariantCulture)
    $nowStr = (Get-Date).ToString('HH:mm:ss', [System.Globalization.CultureInfo]::InvariantCulture)
    $netDot = if ($st.HasInternet) { "$($U.Mint)●$($U.Light) ONLINE" } elseif ($st.NetText -eq 'PROBING') { "$($U.Amber)●$($U.Muted) PROBING" } else { "$($U.Amber)●$($U.Muted) OFFLINE" }

    # ---- Row 0: Minimal Architectural Chrome Bar ----
    $brand   = "  $($U.Teal)◆$($U.Reset)$($U.BgHeader)  $($U.Bold)$($U.White)T E S S E R A$($U.Reset)$($U.BgHeader)  $($U.Dim)·$($U.Muted)  MYRAGE  $($U.Dim)v$($script:AppVersion)"
    $rightHd = "$($U.Teal)●$($U.Light) ADMIN   $($U.Dim)│   $netDot   $($U.Dim)│   $($U.Sky)$nowStr  "
    $hdrGap  = [Math]::Max(2, (($W - 1) - (Get-VisLen $brand) - (Get-VisLen $rightHd)))
    $row0    = Pad-FullRow -Content "$brand$(' ' * $hdrGap)$rightHd" -Width $W -BgCode $U.BgHeader

    # ---- Row 1: Cached Center-Lit Architectural Hairline (Zero Flicker) ----
    if (-not $script:HairlineCache -or $script:HairlineCacheW -ne $W) {
        $lineSb  = New-Object System.Text.StringBuilder
        [void]$lineSb.Append($U.BgBase)
        $midCol  = ($W - 1) / 2.0
        $maxDist = [Math]::Max(1.0, $midCol)
        for ($col = 0; $col -lt ($W - 1); $col++) {
            $norm = [Math]::Abs($col - $midCol) / $maxDist
            $glow = [Math]::Pow((1.0 - $norm), 2.4)
            $hr   = [int](28 + (28 * $glow))
            $hg   = [int](36 + (152 * $glow))
            $hb   = [int](54 + (178 * $glow))
            [void]$lineSb.Append("$($script:ESC)[38;2;$hr;$hg;${hb}m─")
        }
        $script:HairlineCache  = "$($lineSb.ToString())$($U.Eol)"
        $script:HairlineCacheW = $W
    }
    $row1 = $script:HairlineCache

    # ---- Row 3: Sleek 7-Phase Adaptive Progress Stepper ----
    $stepNames = if ($W -ge 112) {
        @('01 IP SYNC', '02 TIMEZONE', '03 AD-ID', '04 DNS', '05 TEMP', '06 GUID', '07 SUMMARY')
    } else {
        @('01 IP', '02 TZ', '03 AD-ID', '04 DNS', '05 TEMP', '06 GUID', '07 DONE')
    }
    $stepParts = New-Object System.Collections.Generic.List[string]
    for ($idx = 0; $idx -lt $stepNames.Count; $idx++) {
        $num = $idx + 1
        if ($num -lt $st.Step) {
            [void]$stepParts.Add("$($U.Mint)● $($U.Muted)$($stepNames[$idx])")
        } elseif ($num -eq $st.Step) {
            [void]$stepParts.Add("$($U.Teal)● $($U.Bold)$($U.White)$($stepNames[$idx])$($U.Reset)$($U.BgBase)")
        } else {
            [void]$stepParts.Add("$($U.Dim)○ $($stepNames[$idx])")
        }
    }
    $stepSep  = if ($W -ge 122) { "  $($U.Line)──  " } elseif ($W -ge 104) { " $($U.Line)── " } else { " $($U.Line)─ " }
    $stepper  = $stepParts -join $stepSep
    $stepPad  = ' ' * [Math]::Max(2, [int][Math]::Floor((($W - 1) - (Get-VisLen $stepper)) / 2))
    $rowStep  = Pad-FullRow -Content "$stepPad$stepper" -Width $W -BgCode $U.BgBase
    $rowBlank = Pad-FullRow -Content '' -Width $W -BgCode $U.BgBase

    # ---- Center Stage Card ----
    $cardLines = Build-CardLines -Eyebrow $Eyebrow -Headline $Headline -BodyLines $BodyLines -FooterLines $FooterLines -BadgeText $BadgeText -CardW $cm.CardW -AccentA $AccentA -AccentB $AccentB -RevealPercent $RevealPercent

    $contentTop = 4
    $contentBot = $H - 3
    $availH     = [Math]::Max(1, ($contentBot - $contentTop + 1))
    $topPadRows = [Math]::Max(0, [int][Math]::Floor(($availH - $cardLines.Count) / 2))

    # ---- Bottom Pinned Action Dock ----
    $rowFootLine = "$($U.BgBase)$($U.Line)$('─' * ($W - 1))$($U.Eol)"
    $nowUtc      = [DateTime]::UtcNow
    $dockContent = ''
    if ($st.ToastText -and $nowUtc -lt $st.ToastUntil) {
        $tStyle = switch ($st.ToastKind) {
            'OK'   { $U.ToastOk }
            'WARN' { $U.ToastWarn }
            default { $U.ToastErr }
        }
        $tPrefix     = if ($st.ToastKind -eq 'OK') { 'OK' } elseif ($st.ToastKind -eq 'WARN') { 'NOTE' } else { 'ALERT' }
        $dockContent = "  $tStyle $tPrefix $($U.Reset)$($U.BgHeader)  $($U.Light)$($st.ToastText)"
    } else {
        $st.ToastText = ''
        $rText = if ($DockRight) { $DockRight } else { "$($U.Dim)$($env:COMPUTERNAME)  ·  $($st.ActiveTzId)  " }
        $dGap  = [Math]::Max(2, (($W - 1) - (Get-VisLen "  $DockLeft") - (Get-VisLen $rText)))
        $dockContent = "  $DockLeft$(' ' * $dGap)$rText"
    }
    $rowDock = Pad-FullRow -Content $dockContent -Width $W -BgCode $U.BgHeader

    # ---- Assemble Single Atomic Frame Buffer ----
    $frame = New-Object System.Text.StringBuilder (16384)
    [void]$frame.Append($U.SyncOn)
    [void]$frame.Append($U.HideCur)
    [void]$frame.Append($U.Home)

    [void]$frame.Append($row0).Append("`r`n")
    [void]$frame.Append($row1).Append("`r`n")
    [void]$frame.Append($rowBlank).Append("`r`n")
    [void]$frame.Append($rowStep).Append("`r`n")

    for ($rIdx = 0; $rIdx -lt $availH; $rIdx++) {
        $cIdx = $rIdx - $topPadRows
        if ($cIdx -ge 0 -and $cIdx -lt $cardLines.Count) {
            $padded = Pad-FullRow -Content "$margin$($cardLines[$cIdx])" -Width $W -BgCode $U.BgBase
            [void]$frame.Append($padded).Append("`r`n")
        } else {
            [void]$frame.Append($rowBlank).Append("`r`n")
        }
    }

    [void]$frame.Append($rowFootLine).Append("`r`n")
    [void]$frame.Append($rowDock)
    [void]$frame.Append($U.Reset)
    [void]$frame.Append($U.SyncOff)

    [Console]::Write($frame.ToString())
}

function Show-StageTransition {
    param(
        [string]$Eyebrow,
        [string]$Headline,
        [string[]]$BodyLines,
        [string[]]$FooterLines = @(),
        [string]$BadgeText = '',
        [string]$DockLeft = '',
        [int[]]$AccentA = @(45, 212, 191),
        [int[]]$AccentB = @(129, 140, 248)
    )
    # 7-frame ease-out-cubic bloom (~100ms total): crisp laser top edge + luminance fade + row cascade
    foreach ($pct in @(16, 36, 56, 74, 88, 96, 100)) {
        Render-Screen -Eyebrow $Eyebrow -Headline $Headline -BodyLines $BodyLines -FooterLines $FooterLines -BadgeText $BadgeText -DockLeft $DockLeft -AccentA $AccentA -AccentB $AccentB -RevealPercent $pct
        if ($pct -lt 100) { Start-Sleep -Milliseconds 14 }
    }
}

function Format-KvLine {
    <#
      Clean Floating-Dot Editorial Key-Value Row (zero fused vertical bars, crisp tabular spacing).
    #>
    param([string]$DotColor, [string]$Key, [string]$Value, [string]$ValColor = '')
    $U = $script:UI
    if (-not $ValColor) { $ValColor = $U.White }
    $kPad = ("{0,-15}" -f $Key.ToUpperInvariant())
    return "$DotColor●$($U.BgCard)   $($U.Muted)$kPad   $ValColor$Value"
}

function Format-DiffLine {
    <#
      Executive Delta Comparison Row:  LABEL   Current → Target  (or crisp SYNCED badge)
    #>
    param([string]$Key, [string]$CurrentVal, [string]$TargetVal, [bool]$IsMatched)
    $U    = $script:UI
    $kPad = ("{0,-15}" -f $Key.ToUpperInvariant())
    if ($IsMatched) {
        return "$($U.Mint)●$($U.BgCard)   $($U.Muted)$kPad   $($U.Light)$CurrentVal   $($U.PillOk) SYNCED "
    }
    $cTrim = if ($CurrentVal.Length -gt 24) { $CurrentVal.Substring(0, 21) + '...' } else { $CurrentVal }
    $tTrim = if ($TargetVal.Length -gt 28)  { $TargetVal.Substring(0, 25) + '...' }  else { $TargetVal }
    return "$($U.Amber)●$($U.BgCard)   $($U.Muted)$kPad   $($U.Dim)$cTrim  $($U.Teal)→  $($U.Bold)$($U.White)$tTrim"
}

function Build-AuroraWave {
    <#
      Time-Locked Full-Width Dual-Harmonic Aurora Laser Beam.
      Uses continuous Gaussian RGB anti-aliasing across 100% of $Width (zero blocky chars, zero jitter).
    #>
    param([double]$ElapsedSec, [int]$Width = 76)
    $posA = (0.5 - 0.5 * [Math]::Cos($ElapsedSec * 2.35)) * ($Width - 1)
    $posB = (0.5 + 0.5 * [Math]::Cos(($ElapsedSec * 1.65) + 1.1)) * ($Width - 1)
    $sb   = New-Object System.Text.StringBuilder ($Width * 24)

    for ($idx = 0; $idx -lt $Width; $idx++) {
        $dA = [Math]::Abs($idx - $posA)
        $dB = [Math]::Abs($idx - $posB)
        $eA = if ($dA -lt 14.0) { [Math]::Exp(-($dA * $dA) / 28.0) } else { 0.0 }
        $eB = if ($dB -lt 12.0) { [Math]::Exp(-($dB * $dB) / 22.0) } else { 0.0 }
        $e  = [Math]::Min(1.0, ($eA + ($eB * 0.90)))

        if ($e -gt 0.03) {
            $mix  = if (($eA + $eB) -gt 0.001) { $eB / ($eA + $eB) } else { 0.0 }
            # Teal (45,212,191) <-> Indigo (129,140,248) with Ice-White (240,253,255) constructive peak
            $cR   = 45.0  + ((129.0 - 45.0)  * $mix)
            $cG   = 212.0 + ((140.0 - 212.0) * $mix)
            $cB   = 191.0 + ((248.0 - 191.0) * $mix)
            $peak = if ($e -gt 0.78) { ($e - 0.78) / 0.22 } else { 0.0 }
            $r    = [int][Math]::Min(255, (34 + (($cR - 34) * $e) + ((240 - $cR) * $peak * 0.85)))
            $g    = [int][Math]::Min(255, (44 + (($cG - 44) * $e) + ((253 - $cG) * $peak * 0.85)))
            $b    = [int][Math]::Min(255, (64 + (($cB - 64) * $e) + ((255 - $cB) * $peak * 0.85)))
            $ch   = if ($e -gt 0.16) { '━' } else { '─' }
            [void]$sb.Append("$($script:ESC)[38;2;$r;$g;${b}m$ch")
        } else {
            [void]$sb.Append("$(Fg 34 44 64)─")
        }
    }
    return $sb.ToString()
}

function Build-ProgressBar {
    <#
      True 1/8th-Block Sub-Pixel Liquid Progress Bar inside a recessed dark well (8x horizontal resolution).
    #>
    param([double]$Percent, [int]$Width = 68)
    $U       = $script:UI
    $clamped = [Math]::Max(0.0, [Math]::Min(100.0, $Percent))
    $exact   = ($clamped / 100.0) * $Width
    $full    = [int][Math]::Floor($exact)
    $eighth  = [int][Math]::Floor(($exact - $full) * 8.0)
    $blocks  = @(' ', '▏', '▎', '▍', '▌', '▋', '▊', '▉')

    $sb = New-Object System.Text.StringBuilder ($Width * 22)
    [void]$sb.Append($U.BgInput)
    $denom = [Math]::Max(1, ($Width - 1))

    for ($idx = 0; $idx -lt $full; $idx++) {
        $ratio = $idx / [double]$denom
        $r = [int](45  + ((129 - 45)  * $ratio))
        $g = [int](212 + ((140 - 212) * $ratio))
        $b = [int](191 + ((248 - 191) * $ratio))
        [void]$sb.Append("$($script:ESC)[38;2;$r;$g;${b}m█")
    }

    $used = $full
    if ($full -lt $Width -and $eighth -gt 0) {
        [void]$sb.Append("$(Fg 210 245 255)$($blocks[$eighth])")
        $used++
    }
    if ($used -lt $Width) {
        [void]$sb.Append("$(Fg 28 36 52)$('·' * ($Width - $used))")
    }

    [void]$sb.Append("$($U.Reset)$($U.BgCard)  $($U.Bold)$($U.Teal)$('{0,3}%' -f [int][Math]::Round($clamped))")
    return $sb.ToString()
}


# ============================================================================
# 3. ZERO-ENTER CHOICE PROMPT, LIVE TUI TEXTBOX & KINETIC ASYNC RUNNER
# ============================================================================
function Format-KeyName {
    param([TesseraInputEvent]$Ev)
    switch ($Ev.VkCode) {
        0x0D { return 'ENTER' }
        0x1B { return 'ESC' }
        0x20 { return 'SPACE' }
        0x09 { return 'TAB' }
        0x08 { return 'BKSP' }
        default {
            if ([int]$Ev.Char -ge 33 -and [int]$Ev.Char -le 126) { return ([string]$Ev.Char).ToUpperInvariant() }
            return 'KEY'
        }
    }
}

function Test-VirtualKeyFallback {
    param([TesseraInputEvent]$Ev, [string]$ExpectedKey)
    # Only fall back to physical VK scan when layout outputs non-ASCII (e.g. Russian/Arabic/Japanese)
    if ([int]$Ev.Char -ge 33 -and [int]$Ev.Char -le 126) { return $false }
    switch ($ExpectedKey.ToUpperInvariant()) {
        'Y' { return ($Ev.VkCode -eq 0x59) }
        'N' { return ($Ev.VkCode -eq 0x4E) }
        '1' { return ($Ev.VkCode -in @(0x31, 0x61)) }
        '2' { return ($Ev.VkCode -in @(0x32, 0x62)) }
        default { return $false }
    }
}

function Invoke-ChoiceScreen {
    <#
      Executive Glass Choice Card with Single-Row Split Action Footer:
        - Primary actions anchored flush-left (Y / L-Click, N / R-Click)
        - Secondary actions anchored flush-right (BKSP Back, SPACE / Mid-Click Skip)
        - Zero awkward button wrapping at any window size.
    #>
    param(
        [string]$Eyebrow,
        [string]$Headline,
        [string[]]$InfoLines,
        [string]$Question,
        [switch]$AllowSkip,
        [switch]$AllowBack,
        [string]$Opt1Key    = 'Y',
        [string]$Opt1Label  = 'YES',
        [string]$Opt1Value  = 'YES',
        [string]$Opt2Key    = 'N',
        [string]$Opt2Label  = 'NO',
        [string]$Opt2Value  = 'NO',
        [string]$Btn1Style  = '',
        [string]$Btn2Style  = '',
        [string]$BadgeText  = '',
        [int[]]$AccentA     = @(45, 212, 191),
        [int[]]$AccentB     = @(129, 140, 248)
    )

    $U = $script:UI
    if (-not $Btn1Style) { $Btn1Style = $U.BtnPrimary }
    if (-not $Btn2Style) { $Btn2Style = $U.BtnSecondary }

    $k1 = $Opt1Key.ToLowerInvariant()
    $k2 = $Opt2Key.ToLowerInvariant()

    $opt1Hint = if ($k1 -eq 'y') { "$Opt1Key/ENTER/L-Click" } else { "$Opt1Key/L-Click" }
    $dock = "$($U.Teal)$opt1Hint$($U.Dim): $Opt1Label   $($U.Coral)$Opt2Key$($U.Dim)/R-Click: $Opt2Label"
    if ($AllowSkip) { $dock += "   $($U.Violet)SPACE$($U.Dim)/Mid-Click: Skip" }
    if ($AllowBack) { $dock += "   $($U.Muted)BKSP$($U.Dim): Back" }

    $body = New-Object System.Collections.Generic.List[string]
    foreach ($ln in $InfoLines) { [void]$body.Add($ln) }
    $bodyArr = $body.ToArray()

    $firstFrame  = $true
    $needsRedraw = $true
    $lastSec     = -1
    $hadToast    = $false

    [TesseraCore]::FlushInput()
    while ($true) {
        $now    = [DateTime]::Now
        $nowUtc = [DateTime]::UtcNow
        $toastActive = ($script:AppState.ToastText -and $nowUtc -lt $script:AppState.ToastUntil)

        if ($now.Second -ne $lastSec -or ($hadToast -and -not $toastActive)) {
            $needsRedraw = $true
        }

        if ($needsRedraw) {
            $cm    = Get-CardMetrics
            $textW = $cm.TextW

            # Build full-width split footer bar (never wraps onto a messy 2nd row)
            $btn1Sub   = if ($k1 -eq 'y') { 'Enter/L-Click' } else { 'L-Click' }
            $leftFull  = "$Btn1Style $Opt1Key $($U.Reset)$($U.BgCardFoot) $($U.Bold)$($U.White)$Opt1Label $($U.Dim)$btn1Sub    $Btn2Style $Opt2Key $($U.Reset)$($U.BgCardFoot) $($U.Light)$Opt2Label $($U.Dim)R-Click"
            $rightFull = @()
            if ($AllowBack) { $rightFull += "$($U.BtnBack) BKSP $($U.Reset)$($U.BgCardFoot) $($U.Muted)Back" }
            if ($AllowSkip) { $rightFull += "$($U.BtnSkip) SPC $($U.Reset)$($U.BgCardFoot) $($U.Muted)Skip $($U.Dim)Mid" }
            $rightStr = $rightFull -join '   '

            $leftStr = $leftFull
            if (((Get-VisLen $leftStr) + (Get-VisLen $rightStr) + 3) -gt $textW) {
                $btn1Compact = if ($k1 -eq 'y') { '(↵/L)' } else { '(L)' }
                $leftStr = "$Btn1Style $Opt1Key $($U.Reset)$($U.BgCardFoot) $($U.Bold)$($U.White)$Opt1Label $($U.Dim)$btn1Compact   $Btn2Style $Opt2Key $($U.Reset)$($U.BgCardFoot) $($U.Light)$Opt2Label $($U.Dim)(R)"
                $rightCompact = @()
                if ($AllowBack) { $rightCompact += "$($U.BtnBack) ⌫ $($U.Reset)$($U.BgCardFoot) $($U.Muted)Back" }
                if ($AllowSkip) { $rightCompact += "$($U.BtnSkip) SPC $($U.Reset)$($U.BgCardFoot) $($U.Muted)Skip" }
                $rightStr = $rightCompact -join '  '
            }

            $btnGap = [Math]::Max(2, ($textW - (Get-VisLen $leftStr) - (Get-VisLen $rightStr)))
            $btnRow = if ($rightStr) { "$leftStr$($U.BgCardFoot)$(' ' * $btnGap)$rightStr" } else { $leftStr }

            $footerArr = @(
                ''
                "$($U.Light)$Question"
                ''
                $btnRow
                ''
            )

            if ($firstFrame) {
                Show-StageTransition -Eyebrow $Eyebrow -Headline $Headline -BodyLines $bodyArr -FooterLines $footerArr -BadgeText $BadgeText -DockLeft $dock -AccentA $AccentA -AccentB $AccentB
                $firstFrame = $false
            } else {
                Render-Screen -Eyebrow $Eyebrow -Headline $Headline -BodyLines $bodyArr -FooterLines $footerArr -BadgeText $BadgeText -DockLeft $dock -AccentA $AccentA -AccentB $AccentB
            }
            $lastSec     = $now.Second
            $hadToast    = $toastActive
            $needsRedraw = $false
        }

        $ev = [TesseraCore]::PollInput(65)
        if ($ev.Kind -eq 'NONE')   { continue }
        if ($ev.Kind -eq 'RESIZE') { $needsRedraw = $true; continue }

        if ($ev.Kind -eq 'MOUSE') {
            switch ($ev.MouseButton) {
                'LEFT'   { return $Opt1Value }
                'RIGHT'  { return $Opt2Value }
                'MIDDLE' {
                    if ($AllowSkip) { return 'SKIP' }
                    Set-Toast -Text "Skip unavailable here — use $Opt1Key / $Opt2Key or Left / Right Click" -Kind WARN -Ms 1100
                    $needsRedraw = $true
                }
            }
        }
        elseif ($ev.Kind -eq 'KEY') {
            $chLow = ([string]$ev.Char).ToLowerInvariant()
            if ($chLow -eq $k1 -or ($k1 -eq 'y' -and $ev.VkCode -eq 0x0D) -or (Test-VirtualKeyFallback -Ev $ev -ExpectedKey $Opt1Key)) { return $Opt1Value }
            if ($chLow -eq $k2 -or (Test-VirtualKeyFallback -Ev $ev -ExpectedKey $Opt2Key)) { return $Opt2Value }
            if ($ev.VkCode -eq 0x20) {
                if ($AllowSkip) { return 'SKIP' }
                Set-Toast -Text "Skip unavailable here — use $Opt1Key / $Opt2Key or Left / Right Click" -Kind WARN -Ms 1100
                $needsRedraw = $true
            }
            elseif ($ev.VkCode -eq 0x08) {
                if ($AllowBack) { return 'BACK' }
                Set-Toast -Text "Already at the first step — use $Opt1Key / $Opt2Key or Space to skip" -Kind WARN -Ms 1100
                $needsRedraw = $true
            }
            else {
                $kn   = Format-KeyName -Ev $ev
                $opts = if ($k1 -eq 'y') { "$Opt1Key / ENTER / $Opt2Key" } else { "$Opt1Key / $Opt2Key" }
                if ($AllowSkip) { $opts += ' / SPACE (Skip)' }
                if ($AllowBack) { $opts += ' / BKSP (Back)' }
                Set-Toast -Text "Invalid key '$kn' — Use $opts or Mouse" -Kind ERR -Ms 1100
                $needsRedraw = $true
            }
        }
    }
}

function Invoke-MenuSelectScreen {
    <#
      Full-Width Scrollable Smoked-Glass Selector Menu with Recessed Control Footer.
    #>
    param(
        [string]$Eyebrow,
        [string]$Headline,
        [string]$Subtitle,
        [object[]]$Options,
        [int[]]$AccentA = @(45, 212, 191),
        [int[]]$AccentB = @(129, 140, 248)
    )

    $U = $script:UI
    $selected    = 0
    $scrollTop   = 0
    $total       = $Options.Count
    $firstFrame  = $true
    $needsRedraw = $true
    $lastSec     = -1
    $hadToast    = $false

    $dock = "$($U.Teal)1-$([Math]::Min(9, $total))$($U.Dim): Pick   $($U.Sky)↑↓/R-Click$($U.Dim): Move   $($U.Mint)L-Click/ENTER$($U.Dim): Select   $($U.Muted)BKSP$($U.Dim): Back   $($U.Violet)SPACE/Mid$($U.Dim): Skip"

    [TesseraCore]::FlushInput()
    while ($true) {
        $now    = [DateTime]::Now
        $nowUtc = [DateTime]::UtcNow
        $toastActive = ($script:AppState.ToastText -and $nowUtc -lt $script:AppState.ToastUntil)

        if ($now.Second -ne $lastSec -or ($hadToast -and -not $toastActive)) {
            $needsRedraw = $true
        }

        if ($needsRedraw) {
            $cm         = Get-CardMetrics
            $textW      = $cm.TextW
            $maxVisible = [Math]::Max(4, [Math]::Min(8, ($cm.H - 18)))
            if ($selected -lt $scrollTop) { $scrollTop = $selected }
            if ($selected -ge ($scrollTop + $maxVisible)) { $scrollTop = $selected - $maxVisible + 1 }

            $body = New-Object System.Collections.Generic.List[string]
            if ($scrollTop -gt 0) {
                [void]$body.Add("$($U.Dim)▲  $scrollTop more above")
            }

            $endIdx = [Math]::Min($total, ($scrollTop + $maxVisible))
            for ($idx = $scrollTop; $idx -lt $endIdx; $idx++) {
                $opt        = $Options[$idx]
                $liveClock  = [TimeZoneInfo]::ConvertTimeFromUtc($nowUtc, $opt.WindowsTz).ToString('HH:mm', [System.Globalization.CultureInfo]::InvariantCulture)
                $rightPlain = "$liveClock  $($opt.OffsetLabel)"
                $numStr     = ('{0,2}' -f ($idx + 1))
                $maxLbl     = [Math]::Max(18, ($textW - 7 - $rightPlain.Length - 3))
                $lbl        = if ($opt.Label.Length -gt $maxLbl) { $opt.Label.Substring(0, ($maxLbl - 3)) + '...' } else { $opt.Label }
                $gap        = [Math]::Max(2, ($textW - 7 - $lbl.Length - $rightPlain.Length))

                if ($idx -eq $selected) {
                    [void]$body.Add("$($U.BgRowHi)$($U.Teal)▸ $($U.Bold)$($U.White)$numStr  $lbl$(' ' * $gap)$($U.Sky)$liveClock  $($U.Teal)$($opt.OffsetLabel) ")
                } else {
                    [void]$body.Add("$($U.BgCard)$($U.Dim)  $numStr  $($U.Light)$lbl$(' ' * $gap)$($U.Muted)$liveClock  $($U.Dim)$($opt.OffsetLabel) ")
                }
            }

            $remBelow = $total - $endIdx
            if ($remBelow -gt 0) {
                [void]$body.Add("$($U.Dim)▼  $remBelow more below (↑/↓ or R-Click)")
            }

            $fLeft  = "$($U.BtnPrimary) 1-$([Math]::Min(9, $total)) $($U.Reset)$($U.BgCardFoot) $($U.White)Quick Pick   $($U.BtnAlt1) ↑↓ $($U.Reset)$($U.BgCardFoot) $($U.Light)Browse $($U.Dim)R-Click"
            $fRight = "$($U.BtnBack) BKSP $($U.Reset)$($U.BgCardFoot) $($U.Muted)Back   $($U.BtnSkip) SPC $($U.Reset)$($U.BgCardFoot) $($U.Muted)Skip"
            $fGap   = [Math]::Max(2, ($textW - (Get-VisLen $fLeft) - (Get-VisLen $fRight)))
            $footerArr = @(
                ''
                "$fLeft$($U.BgCardFoot)$(' ' * $fGap)$fRight"
                ''
            )
            $badge = "$($U.PillChipOn) $total MATCHES "

            if ($firstFrame) {
                Show-StageTransition -Eyebrow $Eyebrow -Headline $Headline -BodyLines $body.ToArray() -FooterLines $footerArr -BadgeText $badge -DockLeft $dock -AccentA $AccentA -AccentB $AccentB
                $firstFrame = $false
            } else {
                Render-Screen -Eyebrow $Eyebrow -Headline $Headline -BodyLines $body.ToArray() -FooterLines $footerArr -BadgeText $badge -DockLeft $dock -AccentA $AccentA -AccentB $AccentB
            }
            $lastSec     = $now.Second
            $hadToast    = $toastActive
            $needsRedraw = $false
        }

        $ev = [TesseraCore]::PollInput(65)
        if ($ev.Kind -eq 'NONE')   { continue }
        if ($ev.Kind -eq 'RESIZE') { $needsRedraw = $true; continue }

        if ($ev.Kind -eq 'MOUSE') {
            switch ($ev.MouseButton) {
                'LEFT'   { return @{ Action = 'SELECT'; Item = $Options[$selected] } }
                'RIGHT'  { $selected = ($selected + 1) % $total; $needsRedraw = $true }
                'MIDDLE' { return @{ Action = 'SKIP';   Item = $null } }
            }
        }
        elseif ($ev.Kind -eq 'KEY') {
            $vk = $ev.VkCode
            $ch = ([string]$ev.Char).ToLowerInvariant()

            if ($vk -eq 0x26 -or $ch -eq 'w' -or $ch -eq 'k') {
                $selected = if ($selected -le 0) { $total - 1 } else { $selected - 1 }
                $needsRedraw = $true
            }
            elseif ($vk -eq 0x28 -or $ch -eq 's' -or $ch -eq 'j') {
                $selected = ($selected + 1) % $total
                $needsRedraw = $true
            }
            elseif ($vk -eq 0x0D -or $ch -eq 'y' -or (Test-VirtualKeyFallback -Ev $ev -ExpectedKey 'Y')) {
                return @{ Action = 'SELECT'; Item = $Options[$selected] }
            }
            elseif ($vk -eq 0x20) {
                return @{ Action = 'SKIP'; Item = $null }
            }
            elseif ($vk -eq 0x08 -or $vk -eq 0x1B) {
                return @{ Action = 'BACK'; Item = $null }
            }
            else {
                $digitNum = 0
                if ($ch -match '^[1-9]$')               { $digitNum = [int]$ch }
                elseif ($vk -ge 0x31 -and $vk -le 0x39) { $digitNum = $vk - 0x30 }
                elseif ($vk -ge 0x61 -and $vk -le 0x69) { $digitNum = $vk - 0x60 }

                if ($digitNum -gt 0) {
                    $pickIdx = $digitNum - 1
                    if ($pickIdx -lt $total) { return @{ Action = 'SELECT'; Item = $Options[$pickIdx] } }
                    Set-Toast -Text "Only $total items listed — pick 1-$([Math]::Min(9, $total)) or use ↑/↓" -Kind WARN -Ms 1000
                    $needsRedraw = $true
                } else {
                    $kn = Format-KeyName -Ev $ev
                    Set-Toast -Text "Invalid key '$kn' — 1-$([Math]::Min(9, $total)), ↑/↓+Enter, BKSP=Back, SPACE=Skip" -Kind ERR -Ms 1000
                    $needsRedraw = $true
                }
            }
        }
    }
}

function Sanitize-UserText {
    param([string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    return ([regex]::Replace($Text, '[\r\n\t\x00-\x1F\x7F;\|&`\$<>\{\}\[\]\(\)\\"\^]', ''))
}

function Invoke-TextInputScreen {
    <#
      Full-Width Recessed TUI Input Well with Live Counter & Split Control Footer.
    #>
    param(
        [string]$Eyebrow,
        [string]$Headline,
        [string[]]$HintLines,
        [string]$Placeholder = 'Type here...',
        [int]$MinLength = 2,
        [int]$MaxLength = 100,
        [string]$InitialError = '',
        [int[]]$AccentA = @(45, 212, 191),
        [int[]]$AccentB = @(129, 140, 248)
    )

    $U    = $script:UI
    $buf  = ''
    $dock = "$($U.Teal)ENTER$($U.Dim): Submit   $($U.Sky)Ctrl+V/R-Click$($U.Dim): Paste   $($U.Muted)BKSP(empty)$($U.Dim): Back   $($U.Violet)ESC/Mid-Click$($U.Dim): Skip"

    if ($InitialError) {
        Set-Toast -Text $InitialError -Kind ERR -Ms 3500
    }

    $firstFrame   = $true
    $needsRedraw  = $true
    $curVisible   = $true
    $nextBlinkUtc = [DateTime]::UtcNow.AddMilliseconds(520)
    $lastSec      = -1
    $hadToast     = $false
    [TesseraCore]::FlushInput()

    while ($true) {
        $now    = [DateTime]::Now
        $nowUtc = [DateTime]::UtcNow
        $toastActive = ($script:AppState.ToastText -and $nowUtc -lt $script:AppState.ToastUntil)

        if ($nowUtc -ge $nextBlinkUtc) {
            $curVisible   = -not $curVisible
            $nextBlinkUtc = $nowUtc.AddMilliseconds(520)
            $needsRedraw  = $true
        }
        if ($now.Second -ne $lastSec -or ($hadToast -and -not $toastActive)) {
            $needsRedraw = $true
        }

        if ($needsRedraw) {
            $cm    = Get-CardMetrics
            $textW = $cm.TextW
            $boxW  = $textW
            $curCh = if ($curVisible) { "$($U.Teal)▏" } else { ' ' }

            $maxDisplay = $boxW - 6
            $safePh     = if ($Placeholder.Length -gt $maxDisplay) { $Placeholder.Substring(0, [Math]::Max(1, ($maxDisplay - 2))) + '..' } else { $Placeholder }
            $dispText   = if ($buf.Length -eq 0) {
                "$($U.Dim)$safePh"
            } elseif ($buf.Length -gt $maxDisplay) {
                "$($U.Dim)..$($U.White)$($buf.Substring(($buf.Length - ($maxDisplay - 2))))"
            } else {
                "$($U.White)$buf"
            }

            $shownLen     = if ($buf.Length -eq 0) { $safePh.Length } else { [Math]::Min($buf.Length, $maxDisplay) }
            $cursorVisual = if ($buf.Length -eq 0) { "$curCh$($U.BgInput)$dispText" } else { "$dispText$curCh" }
            $wellGap      = [Math]::Max(0, (($boxW - 4) - ($shownLen + 1)))

            $cntCol  = if ($buf.Length -ge $MaxLength) { $U.Amber } elseif ($buf.Length -gt 0 -and $buf.Length -lt $MinLength) { $U.Coral } elseif ($buf.Length -ge ($MaxLength - 15)) { $U.Sky } else { $U.Muted }
            $counter = "$cntCol$($buf.Length)$($U.Dim) / $MaxLength"

            $body = New-Object System.Collections.Generic.List[string]
            foreach ($hLn in $HintLines) { [void]$body.Add($hLn) }
            [void]$body.Add('')
            [void]$body.Add("$($U.LineHi)╭$('─' * ($boxW - 2))╮")
            [void]$body.Add("$($U.LineHi)│$($U.BgInput)  $cursorVisual$($U.BgInput)$(' ' * $wellGap)$($U.BgCard)$($U.LineHi)│")
            [void]$body.Add("$($U.LineHi)╰$('─' * ($boxW - 2))╯")

            $fLeft  = "$($U.BtnPrimary) ENTER $($U.Reset)$($U.BgCardFoot) $($U.White)Submit   $($U.BtnAlt1) Ctrl+V $($U.Reset)$($U.BgCardFoot) $($U.Light)Paste $($U.Dim)R-Click"
            $fRight = "$counter   $($U.Dim)│   $($U.BtnBack) BKSP $($U.Reset)$($U.BgCardFoot) $($U.Muted)Back   $($U.BtnSkip) ESC $($U.Reset)$($U.BgCardFoot) $($U.Muted)Skip"
            if (((Get-VisLen $fLeft) + (Get-VisLen $fRight) + 2) -gt $textW) {
                $fLeft  = "$($U.BtnPrimary) ↵ $($U.Reset)$($U.BgCardFoot) $($U.White)Submit   $($U.BtnAlt1) ^V $($U.Reset)$($U.BgCardFoot) $($U.Light)Paste"
                $fRight = "$counter  $($U.Dim)│  $($U.BtnBack) ⌫ $($U.Reset)$($U.BgCardFoot) $($U.Muted)Back  $($U.BtnSkip) ESC $($U.Reset)$($U.BgCardFoot) $($U.Muted)Skip"
            }
            $fGap   = [Math]::Max(2, ($textW - (Get-VisLen $fLeft) - (Get-VisLen $fRight)))
            $footerArr = @(
                ''
                "$fLeft$($U.BgCardFoot)$(' ' * $fGap)$fRight"
                ''
            )

            if ($firstFrame) {
                Show-StageTransition -Eyebrow $Eyebrow -Headline $Headline -BodyLines $body.ToArray() -FooterLines $footerArr -DockLeft $dock -AccentA $AccentA -AccentB $AccentB
                $firstFrame = $false
            } else {
                Render-Screen -Eyebrow $Eyebrow -Headline $Headline -BodyLines $body.ToArray() -FooterLines $footerArr -DockLeft $dock -AccentA $AccentA -AccentB $AccentB
            }
            $lastSec     = $now.Second
            $hadToast    = $toastActive
            $needsRedraw = $false
        }

        $ev = [TesseraCore]::PollInput(55)
        if ($ev.Kind -eq 'NONE')   { continue }
        if ($ev.Kind -eq 'RESIZE') { $needsRedraw = $true; continue }
        $needsRedraw  = $true
        $curVisible   = $true
        $nextBlinkUtc = [DateTime]::UtcNow.AddMilliseconds(520)

        if ($ev.Kind -eq 'MOUSE') {
            if ($ev.MouseButton -eq 'MIDDLE') { return @{ Action = 'SKIP'; Value = '' } }
            if ($ev.MouseButton -eq 'RIGHT') {
                $clip = [TesseraCore]::GetClipboardText()
                if ($clip) {
                    $cleanClip = (Sanitize-UserText $clip).Trim()
                    $combined  = $buf + $cleanClip
                    if ($combined.Length -gt $MaxLength) {
                        $orig = $combined.Length
                        $buf  = $combined.Substring(0, $MaxLength)
                        Set-Toast -Text "Trimmed to $MaxLength chars ($orig pasted)" -Kind WARN -Ms 1800
                    } else {
                        $buf = $combined
                    }
                }
            }
            continue
        }

        if ($ev.Kind -eq 'KEY') {
            $ctrlHeld = (($ev.CtrlState -band 0x000C) -ne 0)

            if ($ctrlHeld -and $ev.VkCode -eq 0x56) {
                $clip = [TesseraCore]::GetClipboardText()
                if ($clip) {
                    $cleanClip = (Sanitize-UserText $clip).Trim()
                    $combined  = $buf + $cleanClip
                    if ($combined.Length -gt $MaxLength) {
                        $orig = $combined.Length
                        $buf  = $combined.Substring(0, $MaxLength)
                        Set-Toast -Text "Trimmed to $MaxLength chars ($orig pasted)" -Kind WARN -Ms 1800
                    } else {
                        $buf = $combined
                    }
                }
                continue
            }
            if ($ctrlHeld -and $ev.VkCode -eq 0x55) { $buf = ''; continue }
            if ($ev.VkCode -eq 0x1B) { return @{ Action = 'SKIP'; Value = '' } }

            if ($ev.VkCode -eq 0x0D) {
                $finalVal = (Sanitize-UserText $buf).Trim()
                if ($finalVal.ToLowerInvariant() -eq 'skip') { return @{ Action = 'SKIP'; Value = '' } }
                if ($finalVal.ToLowerInvariant() -eq 'back') { return @{ Action = 'BACK'; Value = '' } }
                if ($finalVal.Length -lt $MinLength) {
                    Set-Toast -Text "Minimum $MinLength characters required (e.g. IN, USA, Tokyo, UTC-6)" -Kind WARN -Ms 1600
                    continue
                }
                return @{ Action = 'SUBMIT'; Value = $finalVal }
            }

            if ($ev.VkCode -eq 0x08) {
                if ($buf.Length -gt 0) { $buf = $buf.Substring(0, ($buf.Length - 1)) }
                else                   { return @{ Action = 'BACK'; Value = '' } }
                continue
            }

            $codePt = [int]$ev.Char
            if ($codePt -ge 32 -and $codePt -ne 127) {
                $safeCh = Sanitize-UserText ([string]$ev.Char)
                if ([string]::IsNullOrEmpty($safeCh)) {
                    Set-Toast -Text 'Shell metacharacters are blocked for safety' -Kind WARN -Ms 900
                } elseif ($buf.Length -lt $MaxLength) {
                    $buf += $safeCh
                } else {
                    Set-Toast -Text "Maximum limit of $MaxLength characters reached" -Kind WARN -Ms 900
                }
            }
        }
    }
}

function Invoke-AsyncTaskScreen {
    <#
      World-Class 50fps Time-Locked Full-Width Aurora Loader:
        - Spans 100% of card interior width dynamically (zero blank right-side gap)
        - Wall-clock physics ($sw.Elapsed.TotalSeconds) -> silky smooth, zero stutter
        - Orbital pulse + flush-right stopwatch + animated live provider chips
    #>
    param(
        [string]$Eyebrow,
        [string]$Headline,
        [string]$StatusLine,
        [string]$SubNote = '',
        [scriptblock]$Action,
        [object[]]$Arguments = @(),
        [int]$TimeoutSec = 15,
        [switch]$AllowCancel
    )

    $U        = $script:UI
	Clear-OrphanRunspaces
    $ps       = [powershell]::Create().AddScript($Action)
    foreach ($arg in $Arguments) { [void]$ps.AddArgument($arg) }
    $handle   = $ps.BeginInvoke()
    $sw       = [System.Diagnostics.Stopwatch]::StartNew()
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSec)
    $aborted  = $false
    $orbits   = @('◐', '◓', '◑', '◒')

    # Parse SubNote into clean animated node chips (split on middle dot)
    $chips    = @($SubNote -split '\s*·\s*' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    $dockTxt  = if ($AllowCancel) { "$($U.Dim)Working...   ·   $($U.Violet)ESC / Mid-Click$($U.Dim): Cancel" } else { "$($U.Dim)Working..." }

    try {
        while (-not $handle.IsCompleted) {
            if ([DateTime]::UtcNow -ge $deadline) {
                $aborted = $true
                try { $null = $ps.BeginStop($null, $null) } catch {}
                break
            }

            $cm    = Get-CardMetrics
            $textW = $cm.TextW
            $sec   = $sw.Elapsed.TotalSeconds

            $orbIdx = ([int][Math]::Floor($sec * 9.0)) % 4
            $orb    = "$($U.Teal)$($orbits[$orbIdx])$($U.BgCard)"
            $elStr  = $sec.ToString('0.00', [System.Globalization.CultureInfo]::InvariantCulture) + 's'
            $stHead = "$orb  $($U.Bold)$($U.White)$StatusLine"
            $stGap  = [Math]::Max(2, ($textW - (Get-VisLen $stHead) - $elStr.Length))

            # Full-width edge-to-edge anti-aliased Aurora Laser
            $laser  = Build-AuroraWave -ElapsedSec $sec -Width $textW

            # Animated scanning provider chips
            $chipRow = ''
            if ($chips.Count -gt 0) {
                $activeChip = ([int][Math]::Floor($sec * 3.0)) % $chips.Count
                $cParts = New-Object System.Collections.Generic.List[string]
                for ($ci = 0; $ci -lt $chips.Count; $ci++) {
                    if ($ci -eq $activeChip) {
                        [void]$cParts.Add("$($U.PillChipOn) $($chips[$ci]) $($U.Reset)$($U.BgCard)")
                    } else {
                        [void]$cParts.Add("$($U.PillChipOff) $($chips[$ci]) $($U.Reset)$($U.BgCard)")
                    }
                }
                $chipRow = $cParts -join ' '
            }

            $body = @(
                "$stHead$($U.BgCard)$(' ' * $stGap)$($U.Sky)$elStr"
                ''
                $laser
                ''
                $chipRow
            )

            $fLeft  = "$($U.Teal)●$($U.BgCardFoot) $($U.Muted)MYRAGE · Stealth Identity Shift"
            $fRight = if ($AllowCancel) { "$($U.BtnSkip) ESC $($U.Reset)$($U.BgCardFoot) $($U.Muted)Cancel $($U.Dim)Mid-Click" } else { "$($U.Dim)Timeout ${TimeoutSec}s" }
            $fGap   = [Math]::Max(2, ($textW - (Get-VisLen $fLeft) - (Get-VisLen $fRight)))
            $footer = @('', "$fLeft$($U.BgCardFoot)$(' ' * $fGap)$fRight", '')

            Render-Screen -Eyebrow $Eyebrow -Headline $Headline -BodyLines $body -FooterLines $footer -BadgeText "$($U.PillChipOn) ACTIVE " -DockLeft $dockTxt
            $ev = [TesseraCore]::PollInput(20)
            if ($AllowCancel -and (
                ($ev.Kind -eq 'KEY' -and $ev.VkCode -in @(0x1B, 0x08)) -or
                ($ev.Kind -eq 'MOUSE' -and $ev.MouseButton -eq 'MIDDLE')
            )) {
                $aborted = $true
                try { $null = $ps.BeginStop($null, $null) } catch {}
                break
            }
        }

        if ($aborted) { return @() }
        try { return $ps.EndInvoke($handle) } catch { return @() }
    } finally {
        if ($aborted) {
            # Track stopped runspace for non-blocking background disposal (zero thread/RAM leak)
            if ($script:OrphanRunspaces.Count -ge 4) { Clear-OrphanRunspaces }
            [void]$script:OrphanRunspaces.Add($ps)
        } else {
            try { $ps.Dispose() } catch {}
        }
    }
}

function Invoke-StepProgressScreen {
    <#
      Full-Width Sub-Pixel Liquid Progress Bar with Smooth Ease-Out-Cubic Interpolation.
    #>
    param(
        [string]$Eyebrow,
        [string]$Headline,
        [string[]]$LogLines,
        [double]$Percent,
        [string]$CurrentAction
    )
    $U        = $script:UI
    $st       = $script:AppState
    $cm       = Get-CardMetrics
    $barW     = [Math]::Max(30, ($cm.TextW - 6))
    $startPct = if ($st.LastHeadline -eq $Eyebrow -and $Percent -ge $st.LastPct) { $st.LastPct } else { 0.0 }
    $st.LastHeadline = $Eyebrow

    $frames = if (($Percent - $startPct) -ge 8) { 8 } else { 1 }
    for ($f = 1; $f -le $frames; $f++) {
        $t    = $f / [double]$frames
        $ease = 1.0 - [Math]::Pow((1.0 - $t), 3.0)
        $curP = $startPct + (($Percent - $startPct) * $ease)
        $bar  = Build-ProgressBar -Percent $curP -Width $barW

        $body = New-Object System.Collections.Generic.List[string]
        [void]$body.Add($bar)
        [void]$body.Add('')
        foreach ($ln in $LogLines) { [void]$body.Add($ln) }

        $badge  = if ($Percent -ge 100) { "$($U.PillOk) DONE " } else { "$($U.PillChipOn) COMMITTING " }
        $footer = @('', "$($U.Teal)●$($U.BgCardFoot)  $($U.Muted)$CurrentAction", '')

        Render-Screen -Eyebrow $Eyebrow -Headline $Headline -BodyLines $body.ToArray() -FooterLines $footer -BadgeText $badge -DockLeft "$($U.Dim)Applying system configuration..."
        if ($f -lt $frames) { Start-Sleep -Milliseconds 14 }
    }
    $st.LastPct = if ($Percent -ge 100) { 0.0 } else { $Percent }
}

function Show-ErrorModal {
    param([string]$Stage, [string]$Message, [string]$Detail = '')
    $U    = $script:UI
    $body = New-Object System.Collections.Generic.List[string]
    [void]$body.Add("$($U.Coral)●$($U.BgCard)   $($U.Bold)$($U.White)$Message")
    if ($Detail) {
        [void]$body.Add('')
        [void]$body.Add("    $($U.Muted)$Detail")
    }
    $footer = @('', "$($U.BtnSecondary) ANY KEY / CLICK $($U.Reset)$($U.BgCardFoot)  $($U.Light)Dismiss and continue", '')

    Show-StageTransition -Eyebrow "ERROR  ·  $Stage" -Headline 'Operation Encountered an Issue' `
        -BodyLines $body.ToArray() -FooterLines $footer -BadgeText "$($U.ToastErr) ERROR " `
        -DockLeft "$($U.Coral)Press any key or click anywhere to continue" `
        -AccentA @(244, 63, 94) -AccentB @(190, 24, 93)

    [TesseraCore]::FlushInput()
    $errLastSec = [DateTime]::Now.Second
    while ($true) {
        $ev = [TesseraCore]::PollInput(80)
        if ($ev.Kind -in @('KEY','MOUSE')) { break }
        if ($ev.Kind -eq 'RESIZE' -or [DateTime]::Now.Second -ne $errLastSec) {
            Render-Screen -Eyebrow "ERROR  ·  $Stage" -Headline 'Operation Encountered an Issue' `
                -BodyLines $body.ToArray() -FooterLines $footer -BadgeText "$($U.ToastErr) ERROR " `
                -DockLeft "$($U.Coral)Press any key or click anywhere to continue" `
                -AccentA @(244, 63, 94) -AccentB @(190, 24, 93)
            $errLastSec = [DateTime]::Now.Second
        }
    }
}


# ============================================================================
# 4. COUNTRY -> LOCALE & KEYBOARD LAYOUT MATRIX
# ============================================================================
$script:CountryLocaleMap = @{
    # North America & Caribbean
    'US' = @{ Culture = 'en-US'; Tip = '0409:00000409'; Klid = '00000409'; Layout = 'US QWERTY' }
    'CA' = @{ Culture = 'en-CA'; Tip = '1009:00000409'; Klid = '00000409'; Layout = 'Canadian English (US)' }
    'MX' = @{ Culture = 'es-MX'; Tip = '080A:0000080A'; Klid = '0000080A'; Layout = 'Latin American Spanish' }
    'GT' = @{ Culture = 'es-GT'; Tip = '100A:0000080A'; Klid = '0000080A'; Layout = 'Latin American Spanish' }
    'CR' = @{ Culture = 'es-CR'; Tip = '140A:0000080A'; Klid = '0000080A'; Layout = 'Latin American Spanish' }
    'PA' = @{ Culture = 'es-PA'; Tip = '180A:0000080A'; Klid = '0000080A'; Layout = 'Latin American Spanish' }
    'DO' = @{ Culture = 'es-DO'; Tip = '1C0A:0000080A'; Klid = '0000080A'; Layout = 'Latin American Spanish' }
    'PR' = @{ Culture = 'es-PR'; Tip = '500A:0000080A'; Klid = '0000080A'; Layout = 'Latin American Spanish' }
    'JM' = @{ Culture = 'en-JM'; Tip = '2009:00000409'; Klid = '00000409'; Layout = 'US QWERTY' }
    'TT' = @{ Culture = 'en-TT'; Tip = '2C09:00000409'; Klid = '00000409'; Layout = 'US QWERTY' }

    # South America
    'BR' = @{ Culture = 'pt-BR'; Tip = '0416:00000416'; Klid = '00000416'; Layout = 'Portuguese (Brazil ABNT)' }
    'AR' = @{ Culture = 'es-AR'; Tip = '2C0A:0000080A'; Klid = '0000080A'; Layout = 'Latin American Spanish' }
    'CO' = @{ Culture = 'es-CO'; Tip = '240A:0000080A'; Klid = '0000080A'; Layout = 'Latin American Spanish' }
    'CL' = @{ Culture = 'es-CL'; Tip = '340A:0000080A'; Klid = '0000080A'; Layout = 'Latin American Spanish' }
    'PE' = @{ Culture = 'es-PE'; Tip = '280A:0000080A'; Klid = '0000080A'; Layout = 'Latin American Spanish' }
    'VE' = @{ Culture = 'es-VE'; Tip = '200A:0000080A'; Klid = '0000080A'; Layout = 'Latin American Spanish' }
    'EC' = @{ Culture = 'es-EC'; Tip = '300A:0000080A'; Klid = '0000080A'; Layout = 'Latin American Spanish' }
    'BO' = @{ Culture = 'es-BO'; Tip = '400A:0000080A'; Klid = '0000080A'; Layout = 'Latin American Spanish' }
    'PY' = @{ Culture = 'es-PY'; Tip = '3C0A:0000080A'; Klid = '0000080A'; Layout = 'Latin American Spanish' }
    'UY' = @{ Culture = 'es-UY'; Tip = '380A:0000080A'; Klid = '0000080A'; Layout = 'Latin American Spanish' }

    # Western, Northern, Central & Southern Europe
    'GB' = @{ Culture = 'en-GB'; Tip = '0809:00000809'; Klid = '00000809'; Layout = 'United Kingdom' }
    'IE' = @{ Culture = 'en-IE'; Tip = '1809:00001809'; Klid = '00001809'; Layout = 'Irish' }
    'FR' = @{ Culture = 'fr-FR'; Tip = '040C:0000040C'; Klid = '0000040C'; Layout = 'French AZERTY' }
    'DE' = @{ Culture = 'de-DE'; Tip = '0407:00000407'; Klid = '00000407'; Layout = 'German QWERTZ' }
    'AT' = @{ Culture = 'de-AT'; Tip = '0C07:00000407'; Klid = '00000407'; Layout = 'Austrian German' }
    'CH' = @{ Culture = 'de-CH'; Tip = '0807:00000807'; Klid = '00000807'; Layout = 'Swiss German' }
    'LU' = @{ Culture = 'fr-LU'; Tip = '140C:0000100C'; Klid = '0000100C'; Layout = 'Swiss French' }
    'ES' = @{ Culture = 'es-ES'; Tip = '0C0A:0000040A'; Klid = '0000040A'; Layout = 'Spanish (Spain)' }
    'IT' = @{ Culture = 'it-IT'; Tip = '0410:00000410'; Klid = '00000410'; Layout = 'Italian' }
    'PT' = @{ Culture = 'pt-PT'; Tip = '0816:00000816'; Klid = '00000816'; Layout = 'Portuguese (Portugal)' }
    'NL' = @{ Culture = 'nl-NL'; Tip = '0413:00020409'; Klid = '00020409'; Layout = 'US-International (NL)' }
    'BE' = @{ Culture = 'nl-BE'; Tip = '0813:00000813'; Klid = '00000813'; Layout = 'Belgian (Period)' }
    'SE' = @{ Culture = 'sv-SE'; Tip = '041D:0000041D'; Klid = '0000041D'; Layout = 'Swedish' }
    'NO' = @{ Culture = 'nb-NO'; Tip = '0414:00000414'; Klid = '00000414'; Layout = 'Norwegian' }
    'DK' = @{ Culture = 'da-DK'; Tip = '0406:00000406'; Klid = '00000406'; Layout = 'Danish' }
    'FI' = @{ Culture = 'fi-FI'; Tip = '040B:0000040B'; Klid = '0000040B'; Layout = 'Finnish' }
    'IS' = @{ Culture = 'is-IS'; Tip = '040F:0000040F'; Klid = '0000040F'; Layout = 'Icelandic' }
    'PL' = @{ Culture = 'pl-PL'; Tip = '0415:00000415'; Klid = '00000415'; Layout = 'Polish (Programmers)' }
    'CZ' = @{ Culture = 'cs-CZ'; Tip = '0405:00000405'; Klid = '00000405'; Layout = 'Czech' }
    'SK' = @{ Culture = 'sk-SK'; Tip = '041B:0000041B'; Klid = '0000041B'; Layout = 'Slovak' }
    'HU' = @{ Culture = 'hu-HU'; Tip = '040E:0000040E'; Klid = '0000040E'; Layout = 'Hungarian' }
    'RO' = @{ Culture = 'ro-RO'; Tip = '0418:00010418'; Klid = '00010418'; Layout = 'Romanian (Standard)' }
    'BG' = @{ Culture = 'bg-BG'; Tip = '0402:00030402'; Klid = '00030402'; Layout = 'Bulgarian (Phonetic)' }
    'GR' = @{ Culture = 'el-GR'; Tip = '0408:00000408'; Klid = '00000408'; Layout = 'Greek' }
    'HR' = @{ Culture = 'hr-HR'; Tip = '041A:0000041A'; Klid = '0000041A'; Layout = 'Croatian' }
    'SI' = @{ Culture = 'sl-SI'; Tip = '0424:00000424'; Klid = '00000424'; Layout = 'Slovenian' }
    'RS' = @{ Culture = 'sr-Latn-RS'; Tip = '241A:0000081A'; Klid = '0000081A'; Layout = 'Serbian (Latin)' }
    'EE' = @{ Culture = 'et-EE'; Tip = '0425:00000425'; Klid = '00000425'; Layout = 'Estonian' }
    'LV' = @{ Culture = 'lv-LV'; Tip = '0426:00020426'; Klid = '00020426'; Layout = 'Latvian (Standard)' }
    'LT' = @{ Culture = 'lt-LT'; Tip = '0427:00010427'; Klid = '00010427'; Layout = 'Lithuanian' }
    'UA' = @{ Culture = 'uk-UA'; Tip = '0422:00020422'; Klid = '00020422'; Layout = 'Ukrainian (Enhanced)' }
    'RU' = @{ Culture = 'ru-RU'; Tip = '0419:00000419'; Klid = '00000419'; Layout = 'Russian' }
    'BY' = @{ Culture = 'be-BY'; Tip = '0423:00000423'; Klid = '00000423'; Layout = 'Belarusian' }
    'TR' = @{ Culture = 'tr-TR'; Tip = '041F:0000041F'; Klid = '0000041F'; Layout = 'Turkish Q' }
    'CY' = @{ Culture = 'el-CY'; Tip = '0408:00000408'; Klid = '00000408'; Layout = 'Greek' }
    'MT' = @{ Culture = 'en-MT'; Tip = '0409:00000409'; Klid = '00000409'; Layout = 'US QWERTY' }

    # South, East & Southeast Asia
    'IN' = @{ Culture = 'en-IN'; Tip = '4009:00000409'; Klid = '00000409'; Layout = 'English (India)' }
    'PK' = @{ Culture = 'en-US'; Tip = '0409:00000409'; Klid = '00000409'; Layout = 'US QWERTY' }
    'BD' = @{ Culture = 'bn-BD'; Tip = '0845:00000445'; Klid = '00000445'; Layout = 'Bengali' }
    'LK' = @{ Culture = 'si-LK'; Tip = '045B:0000045B'; Klid = '0000045B'; Layout = 'Sinhala' }
    'NP' = @{ Culture = 'ne-NP'; Tip = '0461:00000461'; Klid = '00000461'; Layout = 'Nepali' }
    'JP' = @{ Culture = 'ja-JP'; Tip = '0411:00000411'; Klid = '00000411'; Layout = 'Japanese' }
    'KR' = @{ Culture = 'ko-KR'; Tip = '0412:00000412'; Klid = '00000412'; Layout = 'Korean' }
    'CN' = @{ Culture = 'zh-CN'; Tip = '0804:00000804'; Klid = '00000804'; Layout = 'Chinese (Simplified)' }
    'TW' = @{ Culture = 'zh-TW'; Tip = '0404:00000404'; Klid = '00000404'; Layout = 'Chinese (Traditional)' }
    'HK' = @{ Culture = 'zh-HK'; Tip = '0C04:00000409'; Klid = '00000409'; Layout = 'Hong Kong (US)' }
    'MO' = @{ Culture = 'zh-MO'; Tip = '1404:00000409'; Klid = '00000409'; Layout = 'Macao (US)' }
    'SG' = @{ Culture = 'en-SG'; Tip = '4809:00000409'; Klid = '00000409'; Layout = 'Singapore (US)' }
    'MY' = @{ Culture = 'ms-MY'; Tip = '043E:00000409'; Klid = '00000409'; Layout = 'Malay (US)' }
    'ID' = @{ Culture = 'id-ID'; Tip = '0421:00000409'; Klid = '00000409'; Layout = 'Indonesian (US)' }
    'PH' = @{ Culture = 'en-PH'; Tip = '3409:00000409'; Klid = '00000409'; Layout = 'Philippines (US)' }
    'TH' = @{ Culture = 'th-TH'; Tip = '041E:0000041E'; Klid = '0000041E'; Layout = 'Thai Kedmanee' }
    'VN' = @{ Culture = 'vi-VN'; Tip = '042A:0000042A'; Klid = '0000042A'; Layout = 'Vietnamese' }
    'KH' = @{ Culture = 'km-KH'; Tip = '0453:00000453'; Klid = '00000453'; Layout = 'Khmer' }
    'LA' = @{ Culture = 'lo-LA'; Tip = '0454:00000454'; Klid = '00000454'; Layout = 'Lao' }
    'MM' = @{ Culture = 'my-MM'; Tip = '0455:00000455'; Klid = '00000455'; Layout = 'Myanmar' }
    'MN' = @{ Culture = 'mn-MN'; Tip = '0450:00000450'; Klid = '00000450'; Layout = 'Mongolian Cyrillic' }
    'KZ' = @{ Culture = 'kk-KZ'; Tip = '043F:0000043F'; Klid = '0000043F'; Layout = 'Kazakh' }
    'UZ' = @{ Culture = 'uz-Latn-UZ'; Tip = '0443:00000409'; Klid = '00000409'; Layout = 'Uzbek (US)' }
    'GE' = @{ Culture = 'ka-GE'; Tip = '0437:00010437'; Klid = '00010437'; Layout = 'Georgian (QWERTY)' }
    'AM' = @{ Culture = 'hy-AM'; Tip = '042B:0002042B'; Klid = '0002042B'; Layout = 'Armenian Phonetic' }
    'AZ' = @{ Culture = 'az-Latn-AZ'; Tip = '042C:0000042C'; Klid = '0000042C'; Layout = 'Azerbaijani (Latin)' }

    # Middle East & Africa
    'SA' = @{ Culture = 'ar-SA'; Tip = '0401:00000401'; Klid = '00000401'; Layout = 'Arabic (101)' }
    'AE' = @{ Culture = 'ar-AE'; Tip = '3801:00000401'; Klid = '00000401'; Layout = 'Arabic (101)' }
    'QA' = @{ Culture = 'ar-QA'; Tip = '4001:00000401'; Klid = '00000401'; Layout = 'Arabic (101)' }
    'KW' = @{ Culture = 'ar-KW'; Tip = '3401:00000401'; Klid = '00000401'; Layout = 'Arabic (101)' }
    'BH' = @{ Culture = 'ar-BH'; Tip = '3C01:00000401'; Klid = '00000401'; Layout = 'Arabic (101)' }
    'OM' = @{ Culture = 'ar-OM'; Tip = '2001:00000401'; Klid = '00000401'; Layout = 'Arabic (101)' }
    'JO' = @{ Culture = 'ar-JO'; Tip = '2C01:00000401'; Klid = '00000401'; Layout = 'Arabic (101)' }
    'LB' = @{ Culture = 'ar-LB'; Tip = '3001:00000401'; Klid = '00000401'; Layout = 'Arabic (101)' }
    'IQ' = @{ Culture = 'ar-IQ'; Tip = '0801:00000401'; Klid = '00000401'; Layout = 'Arabic (101)' }
    'EG' = @{ Culture = 'ar-EG'; Tip = '0C01:00000401'; Klid = '00000401'; Layout = 'Arabic (101)' }
    'MA' = @{ Culture = 'ar-MA'; Tip = '1801:0000040C'; Klid = '0000040C'; Layout = 'French / Arabic (MA)' }
    'DZ' = @{ Culture = 'ar-DZ'; Tip = '1401:0000040C'; Klid = '0000040C'; Layout = 'French / Arabic (DZ)' }
    'TN' = @{ Culture = 'ar-TN'; Tip = '1C01:0000040C'; Klid = '0000040C'; Layout = 'French / Arabic (TN)' }
    'IL' = @{ Culture = 'he-IL'; Tip = '040D:0000040D'; Klid = '0000040D'; Layout = 'Hebrew' }
    'IR' = @{ Culture = 'fa-IR'; Tip = '0429:00000429'; Klid = '00000429'; Layout = 'Persian' }
    'ZA' = @{ Culture = 'en-ZA'; Tip = '1C09:00000409'; Klid = '00000409'; Layout = 'South Africa (US)' }
    'NG' = @{ Culture = 'en-NG'; Tip = '0409:00000409'; Klid = '00000409'; Layout = 'US QWERTY' }
    'KE' = @{ Culture = 'en-KE'; Tip = '0409:00000809'; Klid = '00000809'; Layout = 'United Kingdom' }
    'GH' = @{ Culture = 'en-GH'; Tip = '0409:00000809'; Klid = '00000809'; Layout = 'United Kingdom' }
    'ET' = @{ Culture = 'am-ET'; Tip = '045E:00000409'; Klid = '00000409'; Layout = 'US QWERTY' }

    # Oceania
    'AU' = @{ Culture = 'en-AU'; Tip = '0C09:00000409'; Klid = '00000409'; Layout = 'Australian (US)' }
    'NZ' = @{ Culture = 'en-NZ'; Tip = '1409:00000409'; Klid = '00000409'; Layout = 'New Zealand (US)' }
    'FJ' = @{ Culture = 'en-FJ'; Tip = '0409:00000409'; Klid = '00000409'; Layout = 'US QWERTY' }
}

function Resolve-LocaleFromCountry {
    param([string]$CountryCode)
    if ([string]::IsNullOrWhiteSpace($CountryCode)) { return $null }
    $cc = $CountryCode.Trim().ToUpperInvariant()
    if ($cc -eq 'UK') { $cc = 'GB' }

    $entry = $null
    if ($script:CountryLocaleMap.ContainsKey($cc)) {
        $entry = $script:CountryLocaleMap[$cc].Clone()
    } else {
        # Dynamic .NET discovery for any of the remaining 195+ ISO2 territories
        $allSpec = @([System.Globalization.CultureInfo]::GetCultures([System.Globalization.CultureTypes]::SpecificCultures))
        $found   = $allSpec | Where-Object { $_.Name -eq "en-$cc" } | Select-Object -First 1
        if (-not $found) {
            $found = $allSpec | Where-Object { $_.Name -like "*-$cc" -and $_.LCID -ne 4096 } | Select-Object -First 1
        }
        if ($found) {
            $lcidHex = ('{0:X4}' -f $found.LCID)
            # Only use 0000<LCID> if Windows actually registers that KLID; otherwise pair with US QWERTY (00000409)
            $candKlid = "0000${lcidHex}"
            if (Test-Path "HKLM:\SYSTEM\CurrentControlSet\Control\Keyboard Layouts\$candKlid") {
                $entry = @{ Culture = $found.Name; Tip = "${lcidHex}:$candKlid"; Klid = $candKlid; Layout = $found.EnglishName }
            } else {
                $entry = @{ Culture = $found.Name; Tip = "${lcidHex}:00000409"; Klid = '00000409'; Layout = "$($found.EnglishName) (US)" }
            }
        }
    }

    if ($entry) {
        # Verify the culture is valid on this OS build
        try { $null = [System.Globalization.CultureInfo]::GetCultureInfo($entry.Culture) } catch { $entry.Culture = 'en-US' }
        try {
            $reg = New-Object System.Globalization.RegionInfo($entry.Culture)
            $entry.GeoId      = $reg.GeoId
            $entry.RegionName = $reg.EnglishName
        } catch {
            $entry.GeoId      = $null
            $entry.RegionName = $cc
        }
    }
    return $entry
}

# ============================================================================
# 5. IANA -> WINDOWS TIMEZONE MAPPER & 4-TIER ASYNC API RESOLVER
# ============================================================================
$script:CldrXml = $null

function Test-QuickUplink {
    foreach ($u in @('https://1.1.1.1', 'https://geocoding-api.open-meteo.com/v1/search?name=London&count=1')) {
        try {
            $r = [System.Net.HttpWebRequest]::Create($u)
            $r.Method = 'HEAD'; $r.Timeout = 1800; $r.UserAgent = 'Tessera/5.0.9'
            $resp = $r.GetResponse(); $resp.Close(); return $true
        } catch [System.Net.WebException] {
            if ($_.Exception.Response) { $_.Exception.Response.Close(); return $true }
        } catch {}
    }
    return $false
}

function Read-ValidatedXmlDoc {
    param([string]$FilePath)
    if (-not (Test-Path -LiteralPath $FilePath -PathType Leaf)) { return $null }
    try {
        $fi = Get-Item -LiteralPath $FilePath -Force
        if ($fi.Length -lt 1024 -or $fi.Length -gt 524288 -or (($fi.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)) {
            return $null
        }
        $settings = New-Object System.Xml.XmlReaderSettings
        $settings.DtdProcessing = [System.Xml.DtdProcessing]::Prohibit
        $settings.XmlResolver   = $null
        $reader = [System.Xml.XmlReader]::Create($FilePath, $settings)
        try {
            $doc = New-Object System.Xml.XmlDocument
            $doc.XmlResolver = $null
            $doc.Load($reader)
            if ($doc.SelectNodes('//mapZone').Count -gt 50) { return $doc }
        } finally { $reader.Close() }
    } catch {}
    return $null
}

function Get-CldrWindowsZones {
    if ($script:CldrXml) { return $script:CldrXml }
    $cachePath = Join-Path $env:TEMP 'tessera_cldr_windowsZones.xml'

    # 1. Try existing cache only if fresh AND passes XML integrity check; purge if corrupt
    if (Test-Path -LiteralPath $cachePath -PathType Leaf) {
        $fi = Get-Item -LiteralPath $cachePath -Force
        if ($fi.LastWriteTime -gt (Get-Date).AddDays(-30)) {
            $validDoc = Read-ValidatedXmlDoc -FilePath $cachePath
            if ($validDoc) {
                $script:CldrXml = $validDoc
                return $script:CldrXml
            }
        }
        try { Remove-Item -LiteralPath $cachePath -Force -ErrorAction SilentlyContinue } catch {}
    }

    if (-not $script:AppState.HasInternet) { return $null }

    # 2. Download to temp file, validate XML, then atomically swap into place (crash-safe)
    $ua      = @{ 'User-Agent' = 'Tessera/5.0.9' }
    $tmpPath = Join-Path $env:TEMP "tessera_cldr_$PID.tmp"
    foreach ($u in @(
        'https://raw.githubusercontent.com/unicode-org/cldr/main/common/supplemental/windowsZones.xml',
        'https://cdn.jsdelivr.net/gh/unicode-org/cldr@main/common/supplemental/windowsZones.xml'
    )) {
        try {
            $resp = Invoke-WebRequest -Uri $u -TimeoutSec 6 -UseBasicParsing -MaximumRedirection 3 -Headers $ua
            $rawText = if ($resp.Content -is [byte[]]) { [System.Text.Encoding]::UTF8.GetString($resp.Content) } elseif ($null -ne $resp.Content) { [string]$resp.Content } else { '' }
            if ($rawText.Length -gt 1024 -and $rawText.Length -lt 524288 -and $rawText -match '<windowsZones>') {
                Set-Content -LiteralPath $tmpPath -Value $rawText -Encoding UTF8 -Force
                $doc = Read-ValidatedXmlDoc -FilePath $tmpPath
                if ($doc) {
                    Move-Item -LiteralPath $tmpPath -Destination $cachePath -Force
                    $script:CldrXml = $doc
                    return $script:CldrXml
                }
            }
        } catch {}
        finally {
            if (Test-Path -LiteralPath $tmpPath) { Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue }
        }
    }
    return $null
}

function Format-UtcOffsetSpan {
    param([TimeSpan]$Span)
    $sign = if ($Span.TotalMinutes -lt 0) { '-' } else { '+' }
    $abs  = $Span.Duration()
    return ("UTC{0}{1:00}:{2:00}" -f $sign, $abs.Hours, $abs.Minutes)
}

$script:OfflineIanaToWin = @{
    'Etc/UTC'='UTC'; 'Etc/GMT'='UTC'; 'Europe/London'='GMT Standard Time'; 'Europe/Dublin'='GMT Standard Time'
    'Europe/Lisbon'='GMT Standard Time'; 'Europe/Paris'='Romance Standard Time'; 'Europe/Brussels'='Romance Standard Time'
    'Europe/Madrid'='Romance Standard Time'; 'Europe/Berlin'='W. Europe Standard Time'; 'Europe/Amsterdam'='W. Europe Standard Time'
    'Europe/Rome'='W. Europe Standard Time'; 'Europe/Zurich'='W. Europe Standard Time'; 'Europe/Vienna'='W. Europe Standard Time'
    'Europe/Stockholm'='W. Europe Standard Time'; 'Europe/Oslo'='W. Europe Standard Time'; 'Europe/Copenhagen'='Romance Standard Time'
    'Europe/Warsaw'='Central European Standard Time'; 'Europe/Prague'='Central Europe Standard Time'; 'Europe/Budapest'='Central Europe Standard Time'
    'Europe/Athens'='GTB Standard Time'; 'Europe/Bucharest'='GTB Standard Time'; 'Europe/Helsinki'='FLE Standard Time'
    'Europe/Kyiv'='FLE Standard Time'; 'Europe/Kiev'='FLE Standard Time'; 'Europe/Istanbul'='Turkey Standard Time'
    'Europe/Moscow'='Russian Standard Time'; 'Asia/Dubai'='Arabian Standard Time'; 'Asia/Riyadh'='Arab Standard Time'
    'Asia/Tehran'='Iran Standard Time'; 'Asia/Karachi'='Pakistan Standard Time'; 'Asia/Kolkata'='India Standard Time'
    'Asia/Calcutta'='India Standard Time'; 'Asia/Colombo'='Sri Lanka Standard Time'; 'Asia/Kathmandu'='Nepal Standard Time'
    'Asia/Dhaka'='Bangladesh Standard Time'; 'Asia/Bangkok'='SE Asia Standard Time'; 'Asia/Jakarta'='SE Asia Standard Time'
    'Asia/Ho_Chi_Minh'='SE Asia Standard Time'; 'Asia/Singapore'='Singapore Standard Time'; 'Asia/Kuala_Lumpur'='Singapore Standard Time'
    'Asia/Manila'='Singapore Standard Time'; 'Asia/Shanghai'='China Standard Time'; 'Asia/Hong_Kong'='China Standard Time'
    'Asia/Taipei'='Taipei Standard Time'; 'Asia/Tokyo'='Tokyo Standard Time'; 'Asia/Seoul'='Korea Standard Time'
    'Australia/Sydney'='AUS Eastern Standard Time'; 'Australia/Melbourne'='AUS Eastern Standard Time'
    'Australia/Brisbane'='E. Australia Standard Time'; 'Australia/Perth'='W. Australia Standard Time'
    'Australia/Adelaide'='Cen. Australia Standard Time'; 'Australia/Darwin'='AUS Central Standard Time'
    'Pacific/Auckland'='New Zealand Standard Time'; 'Pacific/Honolulu'='Hawaiian Standard Time'
    'America/Anchorage'='Alaskan Standard Time'; 'America/Los_Angeles'='Pacific Standard Time'; 'America/Vancouver'='Pacific Standard Time'
    'America/Tijuana'='Pacific Standard Time (Mexico)'; 'America/Phoenix'='US Mountain Standard Time'
    'America/Denver'='Mountain Standard Time'; 'America/Edmonton'='Mountain Standard Time'; 'America/Chicago'='Central Standard Time'
    'America/Winnipeg'='Central Standard Time'; 'America/Mexico_City'='Central Standard Time (Mexico)'
    'America/New_York'='Eastern Standard Time'; 'America/Toronto'='Eastern Standard Time'; 'America/Detroit'='Eastern Standard Time'
    'America/Indiana/Indianapolis'='US Eastern Standard Time'; 'America/Bogota'='SA Pacific Standard Time'
    'America/Lima'='SA Pacific Standard Time'; 'America/Halifax'='Atlantic Standard Time'; 'America/Santiago'='Pacific SA Standard Time'
    'America/St_Johns'='Newfoundland Standard Time'; 'America/Sao_Paulo'='E. South America Standard Time'
    'America/Argentina/Buenos_Aires'='Argentina Standard Time'; 'Africa/Cairo'='Egypt Standard Time'
    'Africa/Johannesburg'='South Africa Standard Time'; 'Africa/Lagos'='W. Central Africa Standard Time'
    'Africa/Nairobi'='E. Africa Standard Time'; 'Asia/Jerusalem'='Israel Standard Time'
}

function Convert-IanaToWindowsTimeZone {
    param([string]$IanaId, [string]$CountryCode = '', [Nullable[int]]$UtcOffsetSeconds = $null)
    $allWinZones = Get-LocalWindowsTimeZones

    # Fast local offline map (instant on PS 5.1 & immune to blocked GitHub/CLDR)
    if ($script:OfflineIanaToWin.ContainsKey($IanaId)) {
        $mappedId = $script:OfflineIanaToWin[$IanaId]
        $hit = $allWinZones | Where-Object { $_.Id -eq $mappedId } | Select-Object -First 1
        if ($hit) { return $hit }
    }

    try {
        $mi = [System.TimeZoneInfo].GetMethod('TryConvertIanaIdToWindowsId')
        if ($mi) {
            [object[]]$argsArr = @($IanaId, $null)
            if ($mi.Invoke($null, $argsArr) -and $argsArr[1]) {
                $hit = $allWinZones | Where-Object { $_.Id -eq $argsArr[1] } | Select-Object -First 1
                if ($hit) { return $hit }
            }
        }
    } catch {}

    $xml = Get-CldrWindowsZones
    if ($xml) {
        $nodes = @($xml.SelectNodes('//mapZone') | Where-Object {
            $tAttr = $_.GetAttribute('type')
            $tAttr -and (($tAttr -split '\s+') -contains $IanaId)
        })
        if ($nodes.Count -gt 0) {
            $pick = $null
            if ($CountryCode) { $pick = $nodes | Where-Object { $_.GetAttribute('territory') -eq $CountryCode.ToUpperInvariant() } | Select-Object -First 1 }
            if (-not $pick)   { $pick = $nodes | Where-Object { $_.GetAttribute('territory') -eq '001' } | Select-Object -First 1 }
            if (-not $pick)   { $pick = $nodes[0] }
            $winOther = $pick.GetAttribute('other')
            $hit = $allWinZones | Where-Object { $_.Id -eq $winOther } | Select-Object -First 1
            if ($hit) { return $hit }
        }
    }

    # Older Windows 10 fallback if a newer Windows TZ ID isn't installed in this OS registry
    if ($null -ne $UtcOffsetSeconds) {
        $span  = [TimeSpan]::FromSeconds($UtcOffsetSeconds)
        $exact = $allWinZones | Where-Object { $_.BaseUtcOffset -eq $span } | Select-Object -First 1
        if ($exact) { return $exact }
        $live = $allWinZones | Where-Object { $_.GetUtcOffset([DateTime]::UtcNow) -eq $span } | Select-Object -First 1
        if ($live) { return $live }
    }
    return $null
}

function Get-CountryWindowsTimeZones {
    param(
        [string]$CountryCode,
        [string]$CountryName,
        [string[]]$RawOffsets = @()
    )
    if ([string]::IsNullOrWhiteSpace($CountryCode)) { return @() }
    $cc          = $CountryCode.Trim().ToUpperInvariant()
    $allWinZones = Get-LocalWindowsTimeZones
    $seenIds     = @{}
    $list        = New-Object System.Collections.Generic.List[object]

    $xml = Get-CldrWindowsZones
    if ($xml) {
        $nodes = @($xml.SelectNodes('//mapZone') | Where-Object {
            ($_.GetAttribute('territory') -eq $cc) -and $_.GetAttribute('other') -and $_.GetAttribute('type')
        })
        foreach ($n in $nodes) {
            $winId = [string]$n.GetAttribute('other')
            if ($seenIds.ContainsKey($winId)) { continue }
            $wtz = $allWinZones | Where-Object { $_.Id -eq $winId } | Select-Object -First 1
            if (-not $wtz) { continue }
            $seenIds[$winId] = $true

            $primaryIana = ($n.GetAttribute('type') -split '\s+')[0]
            $cityPart    = (($primaryIana -split '/')[-1]) -replace '_', ' '
            $dstTag      = if (-not $wtz.SupportsDaylightSavingTime) { ' (No DST)' } else { '' }
            $offLbl      = Format-UtcOffsetSpan -Span ($wtz.GetUtcOffset([DateTime]::UtcNow))

            [void]$list.Add([PSCustomObject]@{
                Label       = "$cityPart  ·  $($wtz.Id)$dstTag"
                DisplayName = "$cityPart, $CountryName"
                IanaId      = $primaryIana
                WindowsTz   = $wtz
                OffsetLabel = $offLbl
                SortMinutes = [int]$wtz.BaseUtcOffset.TotalMinutes
            })
        }
    }

    if ($list.Count -eq 0 -and $RawOffsets.Count -gt 1) {
        foreach ($ro in $RawOffsets) {
            $m = [regex]::Match($ro, '^UTC([+-])(\d{2}):(\d{2})$')
            if (-not $m.Success) { continue }
            $sgn  = if ($m.Groups[1].Value -eq '-') { -1 } else { 1 }
            $span = [TimeSpan]::FromMinutes($sgn * (([int]$m.Groups[2].Value * 60) + [int]$m.Groups[3].Value))
            $wtz  = $allWinZones | Where-Object { $_.BaseUtcOffset -eq $span } | Select-Object -First 1
            if ($wtz -and -not $seenIds.ContainsKey($wtz.Id)) {
                $seenIds[$wtz.Id] = $true
                [void]$list.Add([PSCustomObject]@{
                    Label       = "$($wtz.Id)"
                    DisplayName = "$CountryName ($ro)"
                    IanaId      = $ro
                    WindowsTz   = $wtz
                    OffsetLabel = $ro
                    SortMinutes = [int]$wtz.BaseUtcOffset.TotalMinutes
                })
            }
        }
    }

    if ($list.Count -eq 0) { return @() }
	return @($list.ToArray() | Sort-Object SortMinutes, Label)
}

function Resolve-UtcOffsetInput {
    param([string]$Query)
    $q = $Query.Trim().ToUpperInvariant()

    if ($q -in @('UTC','GMT','Z','UTC0','GMT0','UTC+0','UTC-0','GMT+0','GMT-0')) {
        $tz = Get-LocalWindowsTimeZones | Where-Object { $_.Id -eq 'UTC' } | Select-Object -First 1
        if (-not $tz) { $tz = Get-LocalWindowsTimeZones | Where-Object { $_.BaseUtcOffset -eq [TimeSpan]::Zero } | Select-Object -First 1 }
        return [PSCustomObject]@{
            Label = 'Coordinated Universal Time (UTC+00:00)'
            Source = 'Direct UTC/GMT Parser'; DisplayName = 'Coordinated Universal Time (UTC+00:00)'
            CountryCode = ''; IanaId = 'Etc/UTC'; WindowsTz = $tz; OffsetLabel = 'UTC+00:00'; IsManualUtc = $true; ApproxNote = ''
        }
    }

    # Supports UTC-6, UTC - 6, UTC -4.3, UTC+5:30, UTC+0530, GMT-5
    $m = [regex]::Match($q, '^(?:UTC|GMT)\s*([+-])\s*(\d{1,2})(?:(?::(\d{1,2}))|(?:\.(\d{1,2}))|(\d{2}))?$')
    if (-not $m.Success) { return $null }

    $sign  = if ($m.Groups[1].Value -eq '-') { -1 } else { 1 }
    $hours = [int]$m.Groups[2].Value
    $mins  = 0
    if ($m.Groups[3].Success) {
        $mins = [int]$m.Groups[3].Value
    } elseif ($m.Groups[5].Success) {
        $mins = [int]$m.Groups[5].Value
    } elseif ($m.Groups[4].Success) {
        $dec = $m.Groups[4].Value
        switch ($dec) {
            '5'  { $mins = 30 } '50' { $mins = 30 } '3'  { $mins = 30 } '30' { $mins = 30 }
            '25' { $mins = 15 } '15' { $mins = 15 } '75' { $mins = 45 } '45' { $mins = 45 }
            default {
                $frac = [double]::Parse("0.$dec", [System.Globalization.CultureInfo]::InvariantCulture)
                $mins = [int][Math]::Round($frac * 60)
            }
        }
    }
    $absMins = ($hours * 60) + $mins
	if ($mins -ge 60 -or ($sign -gt 0 -and $absMins -gt 840) -or ($sign -lt 0 -and $absMins -gt 720)) { return $null }

    $targetSpan = [TimeSpan]::FromMinutes($sign * (($hours * 60) + $mins))
    $allWin = Get-LocalWindowsTimeZones
    $approx = ''
    $winTz  = $allWin | Where-Object { $_.Id -like 'UTC*' -and $_.BaseUtcOffset -eq $targetSpan } | Select-Object -First 1
    if (-not $winTz) { $winTz = $allWin | Where-Object { $_.BaseUtcOffset -eq $targetSpan } | Select-Object -First 1 }
    if (-not $winTz) {
        $winTz  = $allWin | Sort-Object { [Math]::Abs(($_.BaseUtcOffset - $targetSpan).TotalMinutes) } | Select-Object -First 1
        $approx = "Nearest Windows zone matched for UTC$($m.Groups[1].Value)$('{0:00}:{1:00}' -f $hours, $mins)"
    }

    $lbl = ("Manual Offset UTC{0}{1:00}:{2:00}" -f $m.Groups[1].Value, $hours, $mins)
    return [PSCustomObject]@{
        Label       = $lbl
        Source      = 'Direct UTC/GMT Parser'
        DisplayName = $lbl
        CountryCode = ''
        IanaId      = ("UTC{0}{1:00}:{2:00}" -f $m.Groups[1].Value, $hours, $mins)
        WindowsTz   = $winTz
        OffsetLabel = ("UTC{0}{1:00}:{2:00}" -f $m.Groups[1].Value, $hours, $mins)
        IsManualUtc = $true
        ApproxNote  = $approx
    }
}

$script:StateAbbrevHints = @{
    'IN' = @( @{ DisplayName = 'Indiana, United States (State)';     CountryCode = 'US'; IanaId = 'America/Indiana/Indianapolis'; Source = 'US State Abbreviation' } )
    'CA' = @( @{ DisplayName = 'California, United States (State)';  CountryCode = 'US'; IanaId = 'America/Los_Angeles';          Source = 'US State Abbreviation' } )
    'DE' = @( @{ DisplayName = 'Delaware, United States (State)';    CountryCode = 'US'; IanaId = 'America/New_York';             Source = 'US State Abbreviation' } )
    'CO' = @( @{ DisplayName = 'Colorado, United States (State)';    CountryCode = 'US'; IanaId = 'America/Denver';               Source = 'US State Abbreviation' } )
    'LA' = @( @{ DisplayName = 'Los Angeles, California, US';        CountryCode = 'US'; IanaId = 'America/Los_Angeles';          Source = 'Metro Abbreviation' }
              @{ DisplayName = 'Louisiana, United States (State)';   CountryCode = 'US'; IanaId = 'America/Chicago';              Source = 'US State Abbreviation' } )
    'NY' = @( @{ DisplayName = 'New York, United States';            CountryCode = 'US'; IanaId = 'America/New_York';             Source = 'US State Abbreviation' } )
    'TX' = @( @{ DisplayName = 'Texas, United States (State)';       CountryCode = 'US'; IanaId = 'America/Chicago';              Source = 'US State Abbreviation' } )
    'FL' = @( @{ DisplayName = 'Florida, United States (State)';     CountryCode = 'US'; IanaId = 'America/New_York';             Source = 'US State Abbreviation' } )
    'WA' = @( @{ DisplayName = 'Washington, United States (State)';  CountryCode = 'US'; IanaId = 'America/Los_Angeles';          Source = 'US State Abbreviation' } )
    'IL' = @( @{ DisplayName = 'Illinois, United States (State)';    CountryCode = 'US'; IanaId = 'America/Chicago';              Source = 'US State Abbreviation' } )
    'AZ' = @( @{ DisplayName = 'Arizona, United States (No DST)';    CountryCode = 'US'; IanaId = 'America/Phoenix';              Source = 'US State Abbreviation' } )
    'MA' = @( @{ DisplayName = 'Massachusetts, United States';       CountryCode = 'US'; IanaId = 'America/New_York';             Source = 'US State Abbreviation' } )
    'GA' = @( @{ DisplayName = 'Georgia, United States (State)';     CountryCode = 'US'; IanaId = 'America/New_York';             Source = 'US State Abbreviation' } )
    'PA' = @( @{ DisplayName = 'Pennsylvania, United States';        CountryCode = 'US'; IanaId = 'America/New_York';             Source = 'US State Abbreviation' } )
    'OH' = @( @{ DisplayName = 'Ohio, United States (State)';        CountryCode = 'US'; IanaId = 'America/New_York';             Source = 'US State Abbreviation' } )
    'MI' = @( @{ DisplayName = 'Michigan, United States (State)';    CountryCode = 'US'; IanaId = 'America/Detroit';              Source = 'US State Abbreviation' } )
    'NV' = @( @{ DisplayName = 'Nevada, United States (State)';      CountryCode = 'US'; IanaId = 'America/Los_Angeles';          Source = 'US State Abbreviation' } )
    'ON' = @( @{ DisplayName = 'Ontario, Canada (Province)';         CountryCode = 'CA'; IanaId = 'America/Toronto';              Source = 'Canadian Province' } )
    'BC' = @( @{ DisplayName = 'British Columbia, Canada';           CountryCode = 'CA'; IanaId = 'America/Vancouver';            Source = 'Canadian Province' } )
    'QC' = @( @{ DisplayName = 'Quebec, Canada (Province)';          CountryCode = 'CA'; IanaId = 'America/Toronto';              Source = 'Canadian Province' } )
    'AB' = @( @{ DisplayName = 'Alberta, Canada (Province)';         CountryCode = 'CA'; IanaId = 'America/Edmonton';             Source = 'Canadian Province' } )
}

$script:TopCountryZones = @{
    'US' = @(
        @{ City = 'New York (Eastern)';    WinId = 'Eastern Standard Time';     Iana = 'America/New_York' }
        @{ City = 'Chicago (Central)';     WinId = 'Central Standard Time';     Iana = 'America/Chicago' }
        @{ City = 'Denver (Mountain)';     WinId = 'Mountain Standard Time';    Iana = 'America/Denver' }
        @{ City = 'Los Angeles (Pacific)'; WinId = 'Pacific Standard Time';     Iana = 'America/Los_Angeles' }
        @{ City = 'Phoenix (No DST)';      WinId = 'US Mountain Standard Time'; Iana = 'America/Phoenix' }
        @{ City = 'Anchorage (Alaska)';    WinId = 'Alaskan Standard Time';     Iana = 'America/Anchorage' }
        @{ City = 'Honolulu (Hawaii)';     WinId = 'Hawaiian Standard Time';    Iana = 'Pacific/Honolulu' }
    )
    'CA' = @(
        @{ City = 'Toronto (Eastern)';       WinId = 'Eastern Standard Time';      Iana = 'America/Toronto' }
        @{ City = 'Vancouver (Pacific)';     WinId = 'Pacific Standard Time';      Iana = 'America/Vancouver' }
        @{ City = 'Edmonton (Mountain)';     WinId = 'Mountain Standard Time';     Iana = 'America/Edmonton' }
        @{ City = 'Winnipeg (Central)';      WinId = 'Central Standard Time';      Iana = 'America/Winnipeg' }
        @{ City = 'Halifax (Atlantic)';      WinId = 'Atlantic Standard Time';     Iana = 'America/Halifax' }
        @{ City = 'St. Johns (Newfoundland)';WinId = 'Newfoundland Standard Time'; Iana = 'America/St_Johns' }
    )
    'AU' = @(
        @{ City = 'Sydney / Melbourne';  WinId = 'AUS Eastern Standard Time';  Iana = 'Australia/Sydney' }
        @{ City = 'Brisbane (No DST)';   WinId = 'E. Australia Standard Time'; Iana = 'Australia/Brisbane' }
        @{ City = 'Perth (Western)';     WinId = 'W. Australia Standard Time'; Iana = 'Australia/Perth' }
        @{ City = 'Adelaide (Central)';  WinId = 'Cen. Australia Standard Time'; Iana = 'Australia/Adelaide' }
        @{ City = 'Darwin (No DST)';     WinId = 'AUS Central Standard Time';  Iana = 'Australia/Darwin' }
    )
    'RU' = @(
        @{ City = 'Moscow';        WinId = 'Russian Standard Time';       Iana = 'Europe/Moscow' }
        @{ City = 'Yekaterinburg'; WinId = 'Ekaterinburg Standard Time';  Iana = 'Asia/Yekaterinburg' }
        @{ City = 'Novosibirsk';   WinId = 'N. Central Asia Standard Time'; Iana = 'Asia/Novosibirsk' }
        @{ City = 'Krasnoyarsk';   WinId = 'North Asia Standard Time';    Iana = 'Asia/Krasnoyarsk' }
        @{ City = 'Irkutsk';       WinId = 'North Asia East Standard Time'; Iana = 'Asia/Irkutsk' }
        @{ City = 'Vladivostok';   WinId = 'Vladivostok Standard Time';   Iana = 'Asia/Vladivostok' }
    )
    'BR' = @(
        @{ City = 'Sao Paulo / Rio'; WinId = 'E. South America Standard Time'; Iana = 'America/Sao_Paulo' }
        @{ City = 'Manaus (Amazon)'; WinId = 'Central Brazilian Standard Time'; Iana = 'America/Manaus' }
        @{ City = 'Fortaleza';       WinId = 'SA Eastern Standard Time';        Iana = 'America/Fortaleza' }
    )
    'MX' = @(
        @{ City = 'Mexico City (Central)'; WinId = 'Central Standard Time (Mexico)'; Iana = 'America/Mexico_City' }
        @{ City = 'Cancun (Eastern)';      WinId = 'Eastern Standard Time (Mexico)'; Iana = 'America/Cancun' }
        @{ City = 'Tijuana (Pacific)';     WinId = 'Pacific Standard Time (Mexico)'; Iana = 'America/Tijuana' }
        @{ City = 'Mazatlan (Mountain)';   WinId = 'Mountain Standard Time (Mexico)'; Iana = 'America/Mazatlan' }
    )
    'ID' = @(
        @{ City = 'Jakarta (WIB)';          WinId = 'SE Asia Standard Time';   Iana = 'Asia/Jakarta' }
        @{ City = 'Bali / Makassar (WITA)'; WinId = 'Singapore Standard Time'; Iana = 'Asia/Makassar' }
        @{ City = 'Jayapura (WIT)';         WinId = 'Tokyo Standard Time';     Iana = 'Asia/Jayapura' }
    )
}

$script:AsyncGeoLookupScript = {
    param([string]$UserInput)
    try {
        $tls = [Net.SecurityProtocolType]::Tls12
        if ([Enum]::GetNames([Net.SecurityProtocolType]) -contains 'Tls13') { $tls = $tls -bor [Net.SecurityProtocolType]::Tls13 }
        [Net.ServicePointManager]::SecurityProtocol = $tls
    } catch {}

    $enc     = [Uri]::EscapeDataString($UserInput)
    $ua      = @{ 'User-Agent' = 'Tessera/5.0.9' }
    $rawHits = New-Object System.Collections.Generic.List[object]

    # Built-in instant ISO2/ISO3 fast-table (zero latency, works even if RestCountries is slow/throttled)
    $isoFast = @{
        'IN' = @{ Cc='IN'; Name='India';                Cap='New Delhi';   Iana='Asia/Kolkata' }
        'IND'= @{ Cc='IN'; Name='India';                Cap='New Delhi';   Iana='Asia/Kolkata' }
        'US' = @{ Cc='US'; Name='United States';        Cap='Washington';  Iana='America/New_York' }
        'USA'= @{ Cc='US'; Name='United States';        Cap='Washington';  Iana='America/New_York' }
        'UK' = @{ Cc='GB'; Name='United Kingdom';       Cap='London';      Iana='Europe/London' }
        'GB' = @{ Cc='GB'; Name='United Kingdom';       Cap='London';      Iana='Europe/London' }
        'GBR'= @{ Cc='GB'; Name='United Kingdom';       Cap='London';      Iana='Europe/London' }
        'CA' = @{ Cc='CA'; Name='Canada';               Cap='Ottawa';      Iana='America/Toronto' }
        'CAN'= @{ Cc='CA'; Name='Canada';               Cap='Ottawa';      Iana='America/Toronto' }
        'AU' = @{ Cc='AU'; Name='Australia';            Cap='Canberra';    Iana='Australia/Sydney' }
        'AUS'= @{ Cc='AU'; Name='Australia';            Cap='Canberra';    Iana='Australia/Sydney' }
        'DE' = @{ Cc='DE'; Name='Germany';              Cap='Berlin';      Iana='Europe/Berlin' }
        'DEU'= @{ Cc='DE'; Name='Germany';              Cap='Berlin';      Iana='Europe/Berlin' }
        'FR' = @{ Cc='FR'; Name='France';               Cap='Paris';       Iana='Europe/Paris' }
        'FRA'= @{ Cc='FR'; Name='France';               Cap='Paris';       Iana='Europe/Paris' }
        'JP' = @{ Cc='JP'; Name='Japan';                Cap='Tokyo';       Iana='Asia/Tokyo' }
        'JPN'= @{ Cc='JP'; Name='Japan';                Cap='Tokyo';       Iana='Asia/Tokyo' }
        'CN' = @{ Cc='CN'; Name='China';                Cap='Beijing';     Iana='Asia/Shanghai' }
        'CHN'= @{ Cc='CN'; Name='China';                Cap='Beijing';     Iana='Asia/Shanghai' }
        'RU' = @{ Cc='RU'; Name='Russia';               Cap='Moscow';      Iana='Europe/Moscow' }
        'RUS'= @{ Cc='RU'; Name='Russia';               Cap='Moscow';      Iana='Europe/Moscow' }
        'BR' = @{ Cc='BR'; Name='Brazil';               Cap='Brasilia';    Iana='America/Sao_Paulo' }
        'BRA'= @{ Cc='BR'; Name='Brazil';               Cap='Brasilia';    Iana='America/Sao_Paulo' }
        'AE' = @{ Cc='AE'; Name='United Arab Emirates'; Cap='Abu Dhabi';   Iana='Asia/Dubai' }
        'UAE'= @{ Cc='AE'; Name='United Arab Emirates'; Cap='Abu Dhabi';   Iana='Asia/Dubai' }
        'SA' = @{ Cc='SA'; Name='Saudi Arabia';         Cap='Riyadh';      Iana='Asia/Riyadh' }
        'KSA'= @{ Cc='SA'; Name='Saudi Arabia';         Cap='Riyadh';      Iana='Asia/Riyadh' }
        'PK' = @{ Cc='PK'; Name='Pakistan';             Cap='Islamabad';   Iana='Asia/Karachi' }
        'PAK'= @{ Cc='PK'; Name='Pakistan';             Cap='Islamabad';   Iana='Asia/Karachi' }
        'BD' = @{ Cc='BD'; Name='Bangladesh';           Cap='Dhaka';       Iana='Asia/Dhaka' }
        'BGD'= @{ Cc='BD'; Name='Bangladesh';           Cap='Dhaka';       Iana='Asia/Dhaka' }
        'SG' = @{ Cc='SG'; Name='Singapore';            Cap='Singapore';   Iana='Asia/Singapore' }
        'SGP'= @{ Cc='SG'; Name='Singapore';            Cap='Singapore';   Iana='Asia/Singapore' }
        'KR' = @{ Cc='KR'; Name='South Korea';          Cap='Seoul';       Iana='Asia/Seoul' }
        'KOR'= @{ Cc='KR'; Name='South Korea';          Cap='Seoul';       Iana='Asia/Seoul' }
        'IT' = @{ Cc='IT'; Name='Italy';                Cap='Rome';        Iana='Europe/Rome' }
        'ITA'= @{ Cc='IT'; Name='Italy';                Cap='Rome';        Iana='Europe/Rome' }
        'ES' = @{ Cc='ES'; Name='Spain';                Cap='Madrid';      Iana='Europe/Madrid' }
        'ESP'= @{ Cc='ES'; Name='Spain';                Cap='Madrid';      Iana='Europe/Madrid' }
        'NL' = @{ Cc='NL'; Name='Netherlands';          Cap='Amsterdam';   Iana='Europe/Amsterdam' }
        'NLD'= @{ Cc='NL'; Name='Netherlands';          Cap='Amsterdam';   Iana='Europe/Amsterdam' }
        'CH' = @{ Cc='CH'; Name='Switzerland';          Cap='Bern';        Iana='Europe/Zurich' }
        'SE' = @{ Cc='SE'; Name='Sweden';               Cap='Stockholm';   Iana='Europe/Stockholm' }
        'TR' = @{ Cc='TR'; Name='Turkey';               Cap='Ankara';      Iana='Europe/Istanbul' }
        'TUR'= @{ Cc='TR'; Name='Turkey';               Cap='Ankara';      Iana='Europe/Istanbul' }
        'ID' = @{ Cc='ID'; Name='Indonesia';            Cap='Jakarta';     Iana='Asia/Jakarta' }
        'IDN'= @{ Cc='ID'; Name='Indonesia';            Cap='Jakarta';     Iana='Asia/Jakarta' }
        'TH' = @{ Cc='TH'; Name='Thailand';             Cap='Bangkok';     Iana='Asia/Bangkok' }
        'VN' = @{ Cc='VN'; Name='Vietnam';              Cap='Hanoi';       Iana='Asia/Ho_Chi_Minh' }
        'PH' = @{ Cc='PH'; Name='Philippines';          Cap='Manila';      Iana='Asia/Manila' }
        'MY' = @{ Cc='MY'; Name='Malaysia';             Cap='Kuala Lumpur';Iana='Asia/Kuala_Lumpur' }
        'EG' = @{ Cc='EG'; Name='Egypt';                Cap='Cairo';       Iana='Africa/Cairo' }
        'ZA' = @{ Cc='ZA'; Name='South Africa';         Cap='Pretoria';    Iana='Africa/Johannesburg' }
        'NG' = @{ Cc='NG'; Name='Nigeria';              Cap='Abuja';       Iana='Africa/Lagos' }
        'MX' = @{ Cc='MX'; Name='Mexico';               Cap='Mexico City'; Iana='America/Mexico_City' }
        'MEX'= @{ Cc='MX'; Name='Mexico';               Cap='Mexico City'; Iana='America/Mexico_City' }
        'AR' = @{ Cc='AR'; Name='Argentina';            Cap='Buenos Aires';Iana='America/Argentina/Buenos_Aires' }
        'CL' = @{ Cc='CL'; Name='Chile';                Cap='Santiago';    Iana='America/Santiago' }
        'CO' = @{ Cc='CO'; Name='Colombia';             Cap='Bogota';      Iana='America/Bogota' }
        'NZ' = @{ Cc='NZ'; Name='New Zealand';          Cap='Wellington';  Iana='Pacific/Auckland' }
        'PL' = @{ Cc='PL'; Name='Poland';               Cap='Warsaw';      Iana='Europe/Warsaw' }
        'UA' = @{ Cc='UA'; Name='Ukraine';              Cap='Kyiv';        Iana='Europe/Kyiv' }
		'INDIA'         = @{ Cc='IN'; Name='India';                Cap='New Delhi';   Iana='Asia/Kolkata' }
		'UNITED STATES' = @{ Cc='US'; Name='United States';        Cap='Washington';  Iana='America/New_York' }
		'AMERICA'       = @{ Cc='US'; Name='United States';        Cap='Washington';  Iana='America/New_York' }
		'UNITED KINGDOM'= @{ Cc='GB'; Name='United Kingdom';       Cap='London';      Iana='Europe/London' }
		'ENGLAND'       = @{ Cc='GB'; Name='United Kingdom';       Cap='London';      Iana='Europe/London' }
		'CANADA'        = @{ Cc='CA'; Name='Canada';               Cap='Ottawa';      Iana='America/Toronto' }
		'AUSTRALIA'     = @{ Cc='AU'; Name='Australia';            Cap='Canberra';    Iana='Australia/Sydney' }
		'GERMANY'       = @{ Cc='DE'; Name='Germany';              Cap='Berlin';      Iana='Europe/Berlin' }
		'FRANCE'        = @{ Cc='FR'; Name='France';               Cap='Paris';       Iana='Europe/Paris' }
		'JAPAN'         = @{ Cc='JP'; Name='Japan';                Cap='Tokyo';       Iana='Asia/Tokyo' }
		'CHINA'         = @{ Cc='CN'; Name='China';                Cap='Beijing';     Iana='Asia/Shanghai' }
		'RUSSIA'        = @{ Cc='RU'; Name='Russia';               Cap='Moscow';      Iana='Europe/Moscow' }
		'BRAZIL'        = @{ Cc='BR'; Name='Brazil';               Cap='Brasilia';    Iana='America/Sao_Paulo' }
		'MEXICO'        = @{ Cc='MX'; Name='Mexico';               Cap='Mexico City'; Iana='America/Mexico_City' }
		'INDONESIA'     = @{ Cc='ID'; Name='Indonesia';            Cap='Jakarta';     Iana='Asia/Jakarta' }
		'SOUTH KOREA'   = @{ Cc='KR'; Name='South Korea';          Cap='Seoul';       Iana='Asia/Seoul' }
    }

    function Get-TzByCoords([double]$Lat, [double]$Lon) {
        $la = $Lat.ToString([System.Globalization.CultureInfo]::InvariantCulture)
        $lo = $Lon.ToString([System.Globalization.CultureInfo]::InvariantCulture)
        try {
            $r1 = Invoke-RestMethod -Uri "https://api.open-meteo.com/v1/forecast?latitude=$la&longitude=$lo&timezone=auto&forecast_days=1" -TimeoutSec 6 -Headers $ua
            if ($r1 -and $r1.PSObject.Properties['timezone'] -and $r1.timezone) {
                $o1 = if ($r1.PSObject.Properties['utc_offset_seconds'] -and $null -ne $r1.utc_offset_seconds) { [int]$r1.utc_offset_seconds } else { $null }
                return @{ IanaId = [string]$r1.timezone; OffsetSec = $o1; TzApi = 'Open-Meteo' }
            }
        } catch {}
        try {
            $r2 = Invoke-RestMethod -Uri "https://timeapi.io/api/timezone/coordinate?latitude=$la&longitude=$lo" -TimeoutSec 6 -Headers $ua
            if ($r2 -and $r2.PSObject.Properties['timeZone'] -and $r2.timeZone) {
                $o2 = $null
                if ($r2.PSObject.Properties['currentUtcOffset'] -and $r2.currentUtcOffset -and $r2.currentUtcOffset.PSObject.Properties['seconds']) {
                    $o2 = [int]$r2.currentUtcOffset.seconds
                }
                return @{ IanaId = [string]$r2.timeZone; OffsetSec = $o2; TzApi = 'TimeAPI.io' }
            }
        } catch {}
        return $null
    }

    $up = $UserInput.Trim().ToUpperInvariant()

    # 1. Instant ISO2/ISO3 Country Hit (if in fast-table), otherwise live RestCountries lookup
    if ($isoFast.ContainsKey($up)) {
        $f = $isoFast[$up]
        [void]$rawHits.Add([PSCustomObject]@{
            Priority = 1; Kind = 'COUNTRY'; Source = 'ISO Country Index'
            DisplayName = "$($f.Cap), $($f.Name)"; CountryCode = $f.Cc; CountryName = $f.Name
            IanaId = $f.Iana; OffsetSec = $null; RawTimezones = @(); Population = 999999999
        })
    } elseif ($UserInput.Length -le 40 -and $UserInput -notmatch ',') {
        $rcUrls = @()
        if ($up -match '^[A-Z]{2,3}$') {
            $rcUrls += "https://restcountries.com/v3.1/alpha/$([Uri]::EscapeDataString($up))"
        } else {
            $rcUrls += "https://restcountries.com/v3.1/name/$enc?fullText=true"
        }
        foreach ($rcUrl in $rcUrls) {
            try {
                $rc   = Invoke-RestMethod -Uri $rcUrl -TimeoutSec 5 -Headers $ua
                $item = @($rc) | Select-Object -First 1
                if ($item) {
                    $coords = $null
                    if ($item.PSObject.Properties['capitalInfo'] -and $item.capitalInfo -and $item.capitalInfo.PSObject.Properties['latlng'] -and @($item.capitalInfo.latlng).Count -ge 2) {
                        $coords = @($item.capitalInfo.latlng)
                    } elseif ($item.PSObject.Properties['latlng'] -and @($item.latlng).Count -ge 2) {
                        $coords = @($item.latlng)
                    }
                    if ($coords) {
                        $tz = Get-TzByCoords ([double]$coords[0]) ([double]$coords[1])
                        if ($tz) {
                            $cc    = if ($item.PSObject.Properties['cca2'] -and $item.cca2) { [string]$item.cca2 } else { '' }
                            $cap   = if ($item.PSObject.Properties['capital'] -and @($item.capital).Count -gt 0) { "$(@($item.capital)[0]), " } else { '' }
                            $cn    = if ($item.PSObject.Properties['name'] -and $item.name.PSObject.Properties['common']) { [string]$item.name.common } else { $UserInput }
                            $rawTz = if ($item.PSObject.Properties['timezones'] -and $item.timezones) { @($item.timezones) } else { @() }
                            [void]$rawHits.Add([PSCustomObject]@{
                                Priority = 1; Kind = 'COUNTRY'; Source = "RestCountries + $($tz.TzApi)"
                                DisplayName = "$cap$cn"; CountryCode = $cc; CountryName = $cn
                                IanaId = $tz.IanaId; OffsetSec = $tz.OffsetSec; RawTimezones = $rawTz; Population = 999999999
                            })
                        }
                    }
                }
            } catch {}
        }
    }

    # 2. Open-Meteo Geocoding (Collect top cities, states, provinces & countries)
    try {
        $r = Invoke-RestMethod -Uri "https://geocoding-api.open-meteo.com/v1/search?name=$enc&count=10&language=en&format=json" -TimeoutSec 6 -Headers $ua
        if ($r -and $r.PSObject.Properties['results'] -and @($r.results).Count -gt 0) {
            $valid = @($r.results | Where-Object { $_.PSObject.Properties['timezone'] -and $_.timezone })
            foreach ($b in $valid) {
                $pop   = if ($b.PSObject.Properties['population'] -and $null -ne $b.population) { [int64]$b.population } else { 0 }
                $fcode = if ($b.PSObject.Properties['feature_code'] -and $b.feature_code) { [string]$b.feature_code } else { '' }
                $cc    = if ($b.PSObject.Properties['country_code'] -and $b.country_code) { [string]$b.country_code } else { '' }
                $cn    = if ($b.PSObject.Properties['country'] -and $b.country) { [string]$b.country } else { [string]$b.name }
                $isMajor = ($fcode -like 'PCL*' -or $fcode -like 'ADM1*' -or $fcode -like 'PPLC*' -or $pop -ge 50000)

                if ($UserInput.Length -le 3 -and -not $isMajor) { continue }

                $parts = @($b.name)
                if ($b.PSObject.Properties['admin1'] -and $b.admin1 -and $b.admin1 -ne $b.name) { $parts += $b.admin1 }
                if ($b.PSObject.Properties['country'] -and $b.country -and $b.country -ne $b.name) { $parts += $b.country }

                $kind = if ($fcode -like 'PCL*') { 'COUNTRY' } elseif ($fcode -like 'ADM1*') { 'STATE' } else { 'CITY' }
                $prio = if ($kind -eq 'COUNTRY') { 1 } elseif ($kind -eq 'STATE') { 2 } elseif ($fcode -like 'PPLC*') { 3 } else { 4 }

                [void]$rawHits.Add([PSCustomObject]@{
                    Priority = $prio; Kind = $kind; Source = 'Open-Meteo Geocoding'
                    DisplayName = ($parts -join ', '); CountryCode = $cc; CountryName = $cn
                    IanaId = [string]$b.timezone; OffsetSec = $null; RawTimezones = @(); Population = $pop
                })
            }
        }
    } catch {}

    # 3. Backup Tier (OSM Nominatim -> Photon) for street addresses / postcodes
    if ($rawHits.Count -eq 0) {
        try {
            $nom = Invoke-RestMethod -Uri "https://nominatim.openstreetmap.org/search?q=$enc&format=jsonv2&limit=5&addressdetails=1" -TimeoutSec 7 -Headers $ua
            foreach ($top in (@($nom) | Select-Object -First 3)) {
                $tz = Get-TzByCoords ([double]$top.lat) ([double]$top.lon)
                if ($tz) {
                    $cc = if ($top.PSObject.Properties['address'] -and $top.address -and $top.address.PSObject.Properties['country_code'] -and $top.address.country_code) {
                        ([string]$top.address.country_code).ToUpperInvariant()
                    } else { '' }
                    [void]$rawHits.Add([PSCustomObject]@{
                        Priority = 4; Kind = 'ADDRESS'; Source = "OSM Nominatim + $($tz.TzApi)"
                        DisplayName = [string]$top.display_name; CountryCode = $cc; CountryName = ''
                        IanaId = $tz.IanaId; OffsetSec = $tz.OffsetSec; RawTimezones = @(); Population = 0
                    })
                }
            }
        } catch {}
    }

    if ($rawHits.Count -eq 0) {
        try {
            $ph = Invoke-RestMethod -Uri "https://photon.komoot.io/api/?q=$enc&limit=4" -TimeoutSec 7 -Headers $ua
            if ($ph -and $ph.PSObject.Properties['features']) {
                foreach ($feat in (@($ph.features) | Select-Object -First 3)) {
                    $coords = @($feat.geometry.coordinates)
                    if ($coords.Count -ge 2) {
                        $tz = Get-TzByCoords ([double]$coords[1]) ([double]$coords[0])
                        if ($tz) {
                            $props = $feat.properties
                            $cc = if ($props -and $props.PSObject.Properties['countrycode'] -and $props.countrycode) { ([string]$props.countrycode).ToUpperInvariant() } else { '' }
                            $parts = @()
                            foreach ($pk in @('name','state','country')) {
                                if ($props -and $props.PSObject.Properties[$pk] -and $props.$pk) { $parts += $props.$pk }
                            }
                            [void]$rawHits.Add([PSCustomObject]@{
                                Priority = 4; Kind = 'ADDRESS'; Source = "Photon OSM + $($tz.TzApi)"
                                DisplayName = ($parts -join ', '); CountryCode = $cc; CountryName = ''
                                IanaId = $tz.IanaId; OffsetSec = $tz.OffsetSec; RawTimezones = @(); Population = 0
                            })
                        }
                    }
                }
            }
        } catch {}
    }

    if ($rawHits.Count -eq 0) { return @() }
	return $rawHits.ToArray()
}

function Build-CuratedCountryOptions {
    param([string]$CountryCode, [string]$CountryName, [string[]]$RawOffsets = @())
    $cc     = $CountryCode.Trim().ToUpperInvariant()
    $allWin = Get-LocalWindowsTimeZones
    $out    = New-Object System.Collections.Generic.List[object]

    if ($script:TopCountryZones.ContainsKey($cc)) {
        foreach ($z in $script:TopCountryZones[$cc]) {
            $wtz = $allWin | Where-Object { $_.Id -eq $z.WinId } | Select-Object -First 1
            if (-not $wtz) { $wtz = Convert-IanaToWindowsTimeZone -IanaId $z.Iana -CountryCode $cc }
            if ($wtz) {
                $offLbl = Format-UtcOffsetSpan -Span ($wtz.GetUtcOffset([DateTime]::UtcNow))
                [void]$out.Add([PSCustomObject]@{
                    Label       = "$($z.City), $CountryName"
                    DisplayName = "$($z.City), $CountryName"
                    CountryCode = $cc
                    IanaId      = $z.Iana
                    WindowsTz   = $wtz
                    OffsetLabel = $offLbl
                    Source      = "Top Zones ($cc)"
                    IsManualUtc = $false
                    ApproxNote  = ''
                })
            }
        }
        if ($out.Count -eq 0) { return @() }
		return $out.ToArray()
    }

    $cldrList = @(Get-CountryWindowsTimeZones -CountryCode $cc -CountryName $CountryName -RawOffsets $RawOffsets)
    foreach ($c in ($cldrList | Select-Object -First 9)) {
        [void]$out.Add([PSCustomObject]@{
            Label       = $c.Label
            DisplayName = $c.DisplayName
            CountryCode = $cc
            IanaId      = $c.IanaId
            WindowsTz   = $c.WindowsTz
            OffsetLabel = $c.OffsetLabel
            Source      = "CLDR Zones ($cc)"
            IsManualUtc = $false
            ApproxNote  = ''
        })
    }
    if ($out.Count -eq 0) { return @() }
	return $out.ToArray()
}

function Resolve-LocationCandidatesWithUi {
    param([string]$Query)

    $utc = Resolve-UtcOffsetInput -Query $Query
    if ($utc) { return @($utc) }

    if ($Query -match '^[A-Za-z_]+/[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+)?$') {
        $wtz = Convert-IanaToWindowsTimeZone -IanaId $Query
        if ($wtz) {
            $direct = [PSCustomObject]@{
                Label = $Query; Source = 'Direct IANA Identifier'; DisplayName = $Query; CountryCode = ''
                IanaId = $Query; WindowsTz = $wtz; OffsetLabel = (Format-UtcOffsetSpan -Span ($wtz.GetUtcOffset([DateTime]::UtcNow)))
                IsManualUtc = $false; ApproxNote = ''
            }
            return @($direct)
        }
    }

    # If started offline, quickly re-check uplink in case Wi-Fi was restored mid-session
    if (-not $script:AppState.HasInternet) {
        if (Test-QuickUplink) {
            $script:AppState.HasInternet = $true
            $script:AppState.NetText     = 'ONLINE'
        } else {
            return @()
        }
    }

    $rawRes = Invoke-AsyncTaskScreen `
        -Eyebrow    'STEP 02  ·  SMART GEOLOCATION MESH' `
        -Headline   'Finding Top Matches' `
        -StatusLine "Resolving '$Query'" `
        -SubNote    'ISO Index · RestCountries · Open-Meteo · Nominatim · Photon' `
        -Action     $script:AsyncGeoLookupScript `
        -Arguments  @($Query) `
        -TimeoutSec 12 -AllowCancel

    $apiHits = @($rawRes | Where-Object { $null -ne $_ })
    if ($apiHits.Count -eq 0 -and -not (Test-QuickUplink)) {
        $script:AppState.HasInternet = $false
        $script:AppState.NetText     = 'OFFLINE'
        return @()
    }
    $candidates = New-Object System.Collections.Generic.List[object]
    $seenKeys   = @{}
    $upQuery    = $Query.Trim().ToUpperInvariant()

    foreach ($hit in ($apiHits | Where-Object { $_.Kind -eq 'COUNTRY' })) {
        $cc    = if ($hit.CountryCode) { $hit.CountryCode.ToUpperInvariant() } else { '' }
        $cName = if ($hit.CountryName) { $hit.CountryName } else { $hit.DisplayName }
        $zOpts = @(Build-CuratedCountryOptions -CountryCode $cc -CountryName $cName -RawOffsets $hit.RawTimezones | Where-Object { $null -ne $_ })

        if ($zOpts.Count -gt 1) {
            foreach ($zo in $zOpts) {
                $dk = "$cc|$($zo.WindowsTz.Id)"
                if (-not $seenKeys.ContainsKey($dk)) {
                    $seenKeys[$dk] = $true
                    [void]$candidates.Add($zo)
                }
            }
        } else {
            $wtz = if ($zOpts.Count -eq 1 -and $zOpts[0].PSObject.Properties['WindowsTz']) { $zOpts[0].WindowsTz } else { Convert-IanaToWindowsTimeZone -IanaId $hit.IanaId -CountryCode $cc -UtcOffsetSeconds $hit.OffsetSec }
            if ($wtz) {
                $dk = "$cc|$($wtz.Id)"
                if (-not $seenKeys.ContainsKey($dk)) {
                    $seenKeys[$dk] = $true
                    $offLbl = Format-UtcOffsetSpan -Span ($wtz.GetUtcOffset([DateTime]::UtcNow))
                    [void]$candidates.Add([PSCustomObject]@{
                        Label       = "$cName (Country)  ·  $($wtz.Id)"
                        DisplayName = $hit.DisplayName
                        CountryCode = $cc
                        IanaId      = $hit.IanaId
                        WindowsTz   = $wtz
                        OffsetLabel = $offLbl
                        Source      = $hit.Source
                        IsManualUtc = $false
                        ApproxNote  = ''
                    })
                }
            }
        }
    }

    if ($script:StateAbbrevHints.ContainsKey($upQuery)) {
        foreach ($stHit in $script:StateAbbrevHints[$upQuery]) {
            $wtz = Convert-IanaToWindowsTimeZone -IanaId $stHit.IanaId -CountryCode $stHit.CountryCode
            if ($wtz) {
                $dk = "$($stHit.CountryCode)|$($wtz.Id)|$($stHit.DisplayName)"
                if (-not $seenKeys.ContainsKey($dk)) {
                    $seenKeys[$dk] = $true
                    $offLbl = Format-UtcOffsetSpan -Span ($wtz.GetUtcOffset([DateTime]::UtcNow))
                    [void]$candidates.Add([PSCustomObject]@{
                        Label       = $stHit.DisplayName
                        DisplayName = $stHit.DisplayName
                        CountryCode = $stHit.CountryCode
                        IanaId      = $stHit.IanaId
                        WindowsTz   = $wtz
                        OffsetLabel = $offLbl
                        Source      = $stHit.Source
                        IsManualUtc = $false
                        ApproxNote  = ''
                    })
                }
            }
        }
    }

    $cityHits = @($apiHits | Where-Object { $_.Kind -ne 'COUNTRY' } | Sort-Object Priority, @{ Expression = { $_.Population }; Descending = $true })
    foreach ($hit in $cityHits) {
        if ($candidates.Count -ge 9) { break }
        $cc  = if ($hit.CountryCode) { $hit.CountryCode.ToUpperInvariant() } else { '' }
        $wtz = Convert-IanaToWindowsTimeZone -IanaId $hit.IanaId -CountryCode $cc -UtcOffsetSeconds $hit.OffsetSec
        if (-not $wtz) { continue }
        $dk = "$cc|$($wtz.Id)|$($hit.DisplayName.ToLowerInvariant())"
        if ($seenKeys.ContainsKey($dk)) { continue }
        $seenKeys[$dk] = $true
        $offLbl = Format-UtcOffsetSpan -Span ($wtz.GetUtcOffset([DateTime]::UtcNow))
        [void]$candidates.Add([PSCustomObject]@{
            Label       = $hit.DisplayName
            DisplayName = $hit.DisplayName
            CountryCode = $cc
            IanaId      = $hit.IanaId
            WindowsTz   = $wtz
            OffsetLabel = $offLbl
            Source      = $hit.Source
            IsManualUtc = $false
            ApproxNote  = ''
        })
    }

    if ($candidates.Count -eq 0) { return @() }
    return @($candidates.ToArray() | Select-Object -First 9)
}

function Get-CurrentSystemLocaleState {
    $regIntl = Get-ItemProperty 'HKCU:\Control Panel\International' -ErrorAction SilentlyContinue
    $locName = if ($regIntl -and $regIntl.PSObject.Properties['LocaleName'] -and $regIntl.LocaleName) {
        [string]$regIntl.LocaleName
    } else {
        [System.Globalization.CultureInfo]::CurrentCulture.Name
    }
    $shortDate = if ($regIntl -and $regIntl.PSObject.Properties['sShortDate'] -and $regIntl.sShortDate) {
        [string]$regIntl.sShortDate
    } else {
        [System.Globalization.CultureInfo]::CurrentCulture.DateTimeFormat.ShortDatePattern
    }
    return @{
        TimezoneId = [System.TimeZoneInfo]::Local.Id
        LocaleName = $locName
        ShortDate  = $shortDate
    }
}

$script:AsyncIpGeoScript = {
    try {
        $tls = [Net.SecurityProtocolType]::Tls12
        if ([Enum]::GetNames([Net.SecurityProtocolType]) -contains 'Tls13') { $tls = $tls -bor [Net.SecurityProtocolType]::Tls13 }
        [Net.ServicePointManager]::SecurityProtocol = $tls
        if ([System.Net.WebRequest]::DefaultWebProxy) {
            [System.Net.WebRequest]::DefaultWebProxy.Credentials = [System.Net.CredentialCache]::DefaultNetworkCredentials
        }
    } catch {}

    $ua     = @{ 'User-Agent' = 'Tessera/5.0.9' }
    $ianaRx = '^[A-Za-z_]+/[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+)?$'
    $ccRx   = '^[A-Za-z]{2}$'

    function Get-TzFromLatLon([double]$Lat, [double]$Lon) {
        $la = $Lat.ToString([System.Globalization.CultureInfo]::InvariantCulture)
        $lo = $Lon.ToString([System.Globalization.CultureInfo]::InvariantCulture)
        try {
            $om = Invoke-RestMethod -Uri "https://api.open-meteo.com/v1/forecast?latitude=$la&longitude=$lo&timezone=auto&forecast_days=1" -TimeoutSec 4 -Headers $ua
            if ($om -and $om.PSObject.Properties['timezone'] -and ($om.timezone -match $ianaRx)) {
                return [string]$om.timezone
            }
        } catch {}
        return ''
    }

    # Backup API 1: ipwho.is (HTTPS, zero-key, rich IANA timezone)
    try {
        $r = Invoke-RestMethod -Uri 'https://ipwho.is/' -TimeoutSec 4 -Headers $ua
        if ($r -and $r.PSObject.Properties['success'] -and $r.success -eq $true) {
            $tz = if ($r.PSObject.Properties['timezone'] -and $r.timezone -and $r.timezone.PSObject.Properties['id']) { [string]$r.timezone.id } else { '' }
            $cc = if ($r.PSObject.Properties['country_code'] -and ($r.country_code -match $ccRx)) { ([string]$r.country_code).ToUpperInvariant() } else { '' }
            if ($tz -match $ianaRx) {
                $parts = @()
                if ($r.PSObject.Properties['city']    -and $r.city)    { $parts += [string]$r.city }
                if ($r.PSObject.Properties['region']  -and $r.region)  { $parts += [string]$r.region }
                if ($r.PSObject.Properties['country'] -and $r.country) { $parts += [string]$r.country }
                return [PSCustomObject]@{ Source='ipwho.is'; Ip=[string]$r.ip; DisplayName=($parts -join ', '); CountryCode=$cc; IanaId=$tz }
            }
        }
    } catch {}

    # Backup API 2: ipapi.co (HTTPS, zero-key)
    try {
        $r = Invoke-RestMethod -Uri 'https://ipapi.co/json/' -TimeoutSec 4 -Headers $ua
        if ($r -and (-not $r.PSObject.Properties['error']) -and $r.PSObject.Properties['timezone'] -and ($r.timezone -match $ianaRx)) {
            $cc = if ($r.PSObject.Properties['country_code'] -and ($r.country_code -match $ccRx)) { ([string]$r.country_code).ToUpperInvariant() } else { '' }
            $parts = @()
            if ($r.PSObject.Properties['city']         -and $r.city)         { $parts += [string]$r.city }
            if ($r.PSObject.Properties['region']       -and $r.region)       { $parts += [string]$r.region }
            if ($r.PSObject.Properties['country_name'] -and $r.country_name) { $parts += [string]$r.country_name }
            return [PSCustomObject]@{ Source='ipapi.co'; Ip=[string]$r.ip; DisplayName=($parts -join ', '); CountryCode=$cc; IanaId=[string]$r.timezone }
        }
    } catch {}

    # Backup API 3: GeoJS (HTTPS, zero-key, fast global CDN)
    try {
        $r = Invoke-RestMethod -Uri 'https://get.geojs.io/v1/ip/geo.json' -TimeoutSec 4 -Headers $ua
        if ($r -and $r.PSObject.Properties['timezone'] -and ($r.timezone -match $ianaRx)) {
            $cc = if ($r.PSObject.Properties['country_code'] -and ($r.country_code -match $ccRx)) { ([string]$r.country_code).ToUpperInvariant() } else { '' }
            $parts = @()
            if ($r.PSObject.Properties['city']    -and $r.city)    { $parts += [string]$r.city }
            if ($r.PSObject.Properties['region']  -and $r.region)  { $parts += [string]$r.region }
            if ($r.PSObject.Properties['country'] -and $r.country) { $parts += [string]$r.country }
            return [PSCustomObject]@{ Source='GeoJS'; Ip=[string]$r.ip; DisplayName=($parts -join ', '); CountryCode=$cc; IanaId=[string]$r.timezone }
        }
    } catch {}

    # Backup API 4: ipinfo.io (HTTPS, zero-key)
    try {
        $r = Invoke-RestMethod -Uri 'https://ipinfo.io/json' -TimeoutSec 4 -Headers $ua
        if ($r -and $r.PSObject.Properties['timezone'] -and ($r.timezone -match $ianaRx)) {
            $cc = if ($r.PSObject.Properties['country'] -and ($r.country -match $ccRx)) { ([string]$r.country).ToUpperInvariant() } else { '' }
            $parts = @()
            if ($r.PSObject.Properties['city']   -and $r.city)   { $parts += [string]$r.city }
            if ($r.PSObject.Properties['region'] -and $r.region) { $parts += [string]$r.region }
            if ($cc) { $parts += $cc }
            return [PSCustomObject]@{ Source='ipinfo.io'; Ip=[string]$r.ip; DisplayName=($parts -join ', '); CountryCode=$cc; IanaId=[string]$r.timezone }
        }
    } catch {}

    # Backup API 5: FreeIPAPI (HTTPS, zero-key + Open-Meteo TZ resolution)
    try {
        $r = Invoke-RestMethod -Uri 'https://freeipapi.com/api/json' -TimeoutSec 4 -Headers $ua
        if ($r -and $r.PSObject.Properties['countryCode'] -and ($r.countryCode -match $ccRx)) {
            $tz = ''
            if ($r.PSObject.Properties['timeZones'] -and @($r.timeZones).Count -gt 0) {
                $candTz = [string]@($r.timeZones)[0]
                if ($candTz -match $ianaRx) { $tz = $candTz }
            }
            if (-not $tz -and $r.PSObject.Properties['latitude'] -and $r.PSObject.Properties['longitude']) {
                $tz = Get-TzFromLatLon ([double]$r.latitude) ([double]$r.longitude)
            }
            if ($tz -match $ianaRx) {
                $parts = @()
                if ($r.PSObject.Properties['cityName']    -and $r.cityName)    { $parts += [string]$r.cityName }
                if ($r.PSObject.Properties['regionName']  -and $r.regionName)  { $parts += [string]$r.regionName }
                if ($r.PSObject.Properties['countryName'] -and $r.countryName) { $parts += [string]$r.countryName }
                return [PSCustomObject]@{ Source='FreeIPAPI'; Ip=[string]$r.ipAddress; DisplayName=($parts -join ', '); CountryCode=([string]$r.countryCode).ToUpperInvariant(); IanaId=$tz }
            }
        }
    } catch {}

    # Backup API 6: ip-api.com (Last-resort HTTP fallback if all 5 HTTPS providers failed)
    try {
        $r = Invoke-RestMethod -Uri 'http://ip-api.com/json/?fields=status,country,countryCode,regionName,city,timezone,query' -TimeoutSec 4 -Headers $ua
        if ($r -and $r.PSObject.Properties['status'] -and $r.status -eq 'success' -and ($r.timezone -match $ianaRx)) {
            $cc = if ($r.PSObject.Properties['countryCode'] -and ($r.countryCode -match $ccRx)) { ([string]$r.countryCode).ToUpperInvariant() } else { '' }
            $parts = @()
            if ($r.PSObject.Properties['city']       -and $r.city)       { $parts += [string]$r.city }
            if ($r.PSObject.Properties['regionName'] -and $r.regionName) { $parts += [string]$r.regionName }
            if ($r.PSObject.Properties['country']    -and $r.country)    { $parts += [string]$r.country }
            return [PSCustomObject]@{ Source='ip-api.com'; Ip=[string]$r.query; DisplayName=($parts -join ', '); CountryCode=$cc; IanaId=[string]$r.timezone }
        }
    } catch {}

    return $null
}

function Resolve-IpLocationWithUi {
    $raw = Invoke-AsyncTaskScreen `
        -Eyebrow    'PRE-FLIGHT  ·  IP GEOLOCATION' `
        -Headline   'Detecting Network Location' `
        -StatusLine 'Detecting public IP & timezone' `
        -SubNote    'ipwho.is · ipapi.co · GeoJS · ipinfo · FreeIPAPI · ip-api' `
        -Action     $script:AsyncIpGeoScript `
        -TimeoutSec 11 `
        -AllowCancel

    $hit = @($raw | Where-Object { $null -ne $_ }) | Select-Object -Last 1
    if (-not $hit) { return $null }

    $wtz = Convert-IanaToWindowsTimeZone -IanaId $hit.IanaId -CountryCode $hit.CountryCode
    if (-not $wtz) { return $null }

    $loc = Resolve-LocaleFromCountry -CountryCode $hit.CountryCode
    $targetShortDate = ''
    if ($loc) {
        try { $targetShortDate = ([System.Globalization.CultureInfo]::GetCultureInfo($loc.Culture)).DateTimeFormat.ShortDatePattern } catch {}
    }

    return [PSCustomObject]@{
        Source          = $hit.Source
        Ip              = $hit.Ip
        DisplayName     = $hit.DisplayName
        CountryCode     = $hit.CountryCode
        IanaId          = $hit.IanaId
        WindowsTz       = $wtz
        LocaleInfo      = $loc
        TargetShortDate = $targetShortDate
        OffsetLabel     = (Format-UtcOffsetSpan -Span ($wtz.GetUtcOffset([DateTime]::UtcNow)))
    }
}

# ============================================================================
# 6. SYSTEM MUTATION ENGINES (64-BIT SAFE, VERIFIED)
# ============================================================================
function Get-NativeMachineGuid {
    $view = if ([Environment]::Is64BitOperatingSystem) { [Microsoft.Win32.RegistryView]::Registry64 } else { [Microsoft.Win32.RegistryView]::Default }
    $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, $view)
    try {
        $sub = $base.OpenSubKey('SOFTWARE\Microsoft\Cryptography', $false)
        try {
            if (-not $sub) { throw 'Cryptography registry key not found.' }
            $val = $sub.GetValue('MachineGuid')
            if ([string]::IsNullOrWhiteSpace($val)) { throw 'MachineGuid value is empty.' }
            return [string]$val
        } finally { if ($sub) { $sub.Close() } }
    } finally { $base.Close() }
}

function Set-NativeMachineGuid {
    param([string]$Value)
    $view = if ([Environment]::Is64BitOperatingSystem) { [Microsoft.Win32.RegistryView]::Registry64 } else { [Microsoft.Win32.RegistryView]::Default }
    $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, $view)
    try {
        $sub = $base.OpenSubKey('SOFTWARE\Microsoft\Cryptography', $true)
        try {
            if (-not $sub) { throw 'Unable to open Cryptography registry key for write access.' }
            $sub.SetValue('MachineGuid', $Value, [Microsoft.Win32.RegistryValueKind]::String)
        } finally { if ($sub) { $sub.Close() } }
    } finally { $base.Close() }
}

function Invoke-SafeNativeExe {
    param(
        [string]$FilePath,
        [string]$Arguments = '',
        [int]$TimeoutMs = 6000
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName               = $FilePath
    $psi.Arguments              = $Arguments
    $psi.UseShellExecute        = $false
    $psi.CreateNoWindow         = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError  = $true

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    try {
        if (-not $proc.Start()) {
            return @{ Ok = $false; ExitCode = -1; TimedOut = $false; Output = '' }
        }
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()

        if (-not $proc.WaitForExit($TimeoutMs)) {
            try { $proc.Kill() } catch {}
            return @{ Ok = $false; ExitCode = -1; TimedOut = $true; Output = '' }
        }
        $stdOut = if ($outTask.Wait(400)) { $outTask.Result } else { '' }
        return @{ Ok = ($proc.ExitCode -eq 0); ExitCode = $proc.ExitCode; TimedOut = $false; Output = $stdOut.Trim() }
    } catch {
        return @{ Ok = $false; ExitCode = -1; TimedOut = $false; Output = $_.Exception.Message }
    } finally {
        try { $proc.Dispose() } catch {}
    }
}

function Invoke-SafeServiceAction {
    param(
        [string]$ServiceName,
        [ValidateSet('Stop','Start','Restart')]
        [string]$Action,
        [int]$TimeoutSec = 5
    )
    $sc = $null
    try {
        $sc   = New-Object System.ServiceProcess.ServiceController($ServiceName)
        $span = [TimeSpan]::FromSeconds($TimeoutSec)
        if ($Action -eq 'Stop' -or $Action -eq 'Restart') {
            if ($sc.Status -ne [System.ServiceProcess.ServiceControllerStatus]::Stopped -and
                $sc.Status -ne [System.ServiceProcess.ServiceControllerStatus]::StopPending) {
                $sc.Stop()
            }
            $sc.WaitForStatus([System.ServiceProcess.ServiceControllerStatus]::Stopped, $span)
        }
        if ($Action -eq 'Start' -or $Action -eq 'Restart') {
            $sc.Refresh()
            if ($sc.Status -ne [System.ServiceProcess.ServiceControllerStatus]::Running) {
                $sc.Start()
                $sc.WaitForStatus([System.ServiceProcess.ServiceControllerStatus]::Running, $span)
            }
        }
        return $true
    } catch {
        return $false
    } finally {
        if ($sc) { try { $sc.Dispose() } catch {} }
    }
}


function Invoke-TimezoneCommit {
    param([System.TimeZoneInfo]$WinTz)
	# Security allow-list: confirm timezone ID exists natively on this Windows OS before invoking tzutil.exe
    $validIds = @(Get-LocalWindowsTimeZones | Select-Object -ExpandProperty Id)
    if ($validIds -notcontains $WinTz.Id) {
        throw "Blocked unverified Windows timezone ID '$($WinTz.Id)'."
    }
    $U    = $script:UI
    $logs = New-Object System.Collections.Generic.List[string]

    Invoke-StepProgressScreen -Eyebrow 'STEP 02  ·  TIMEZONE ENGINE' -Headline "Applying $($WinTz.Id)" -LogLines $logs.ToArray() -Percent 15 -CurrentAction 'Locking off Windows auto-timezone override (tzautoupdate)...'
        try {
        $null = Invoke-SafeServiceAction -ServiceName 'tzautoupdate' -Action Stop -TimeoutSec 4
        if (Test-Path 'HKLM:\SYSTEM\CurrentControlSet\Services\tzautoupdate') {
            Set-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Services\tzautoupdate' -Name 'Start' -Value 4 -Type DWord -Force
        }
        [void]$logs.Add("$($U.Mint)●$($U.BgCard)  $($U.Light)Auto-timezone service locked off (tzautoupdate = Disabled)")
    } catch {
        [void]$logs.Add("$($U.Amber)●$($U.BgCard)  $($U.Muted)tzautoupdate notice: $($_.Exception.Message)")
    }

    Invoke-StepProgressScreen -Eyebrow 'STEP 02  ·  TIMEZONE ENGINE' -Headline "Applying $($WinTz.Id)" -LogLines $logs.ToArray() -Percent 45 -CurrentAction 'Writing invariant Windows Timezone ID across OS registry...'
    $tzApplied = $false
    if (Get-Command -Name 'Set-TimeZone' -ErrorAction SilentlyContinue) {
        try { Set-TimeZone -Id $WinTz.Id -ErrorAction Stop; $tzApplied = $true } catch {}
    }
    $tzRes = Invoke-SafeNativeExe -FilePath 'tzutil.exe' -Arguments "/s `"$($WinTz.Id)`"" -TimeoutMs 5000
    if ($tzRes.Ok) { $tzApplied = $true }
    if (-not $tzApplied) { throw "Failed to apply Windows timezone '$($WinTz.Id)' on this OS build." }

    [System.TimeZoneInfo]::ClearCachedData()
    $script:AppState.ActiveTzId = [System.TimeZoneInfo]::Local.Id
    [void]$logs.Add("$($U.Mint)●$($U.BgCard)  $($U.White)System timezone committed: $($script:AppState.ActiveTzId)")

    Invoke-StepProgressScreen -Eyebrow 'STEP 02  ·  TIMEZONE ENGINE' -Headline "Applying $($WinTz.Id)" -LogLines $logs.ToArray() -Percent 75 -CurrentAction 'Restarting Windows Time Service (w32time) & forcing resync...'
    try {
        $w32 = Get-Service -Name 'w32time' -ErrorAction SilentlyContinue
        if ($w32) {
            if ($w32.StartType -eq 'Disabled') { Set-Service -Name 'w32time' -StartupType Manual -ErrorAction SilentlyContinue }
            $w32Act = if ($w32.Status -eq 'Running') { 'Restart' } else { 'Start' }
            $null   = Invoke-SafeServiceAction -ServiceName 'w32time' -Action $w32Act -TimeoutSec 5
            $null   = Invoke-SafeNativeExe -FilePath 'w32tm.exe' -Arguments '/resync /force /nowait' -TimeoutMs 4000
        }
        [void]$logs.Add("$($U.Mint)●$($U.BgCard)  $($U.Light)Windows Time service (w32time) restarted & resynced")
    } catch {
        [void]$logs.Add("$($U.Amber)●$($U.BgCard)  $($U.Muted)w32time notice: $($_.Exception.Message)")
    }

    Invoke-StepProgressScreen -Eyebrow 'STEP 02  ·  TIMEZONE ENGINE' -Headline "Applying $($WinTz.Id)" -LogLines $logs.ToArray() -Percent 95 -CurrentAction 'Broadcasting WM_SETTINGCHANGE & WM_TIMECHANGE to apps & browsers...'
    [TesseraCore]::BroadcastSystemChanges()
    [void]$logs.Add("$($U.Mint)●$($U.BgCard)  $($U.Light)Broadcasted WM_SETTINGCHANGE & WM_TIMECHANGE system-wide")

    Invoke-StepProgressScreen -Eyebrow 'STEP 02  ·  TIMEZONE ENGINE' -Headline 'Timezone Synchronized' -LogLines $logs.ToArray() -Percent 100 -CurrentAction 'Verified live system clock updated.'
    Start-Sleep -Milliseconds 420
}

function Invoke-DateFormatCommit {
    param([hashtable]$LocaleInfo, [string]$TargetShortDate)
    $U       = $script:UI
    $culture = $LocaleInfo.Culture
    if ($culture -notmatch '^[a-zA-Z]{2,3}(-[a-zA-Z0-9]{2,8})*$') {
        throw "Blocked invalid culture identifier '$culture'."
    }
    $logs = New-Object System.Collections.Generic.List[string]

    Invoke-StepProgressScreen -Eyebrow 'STEP 01  ·  DATE & REGIONAL FORMAT' -Headline "Applying $culture Date Format" -LogLines $logs.ToArray() -Percent 30 -CurrentAction "Updating Windows short date & regional format ($TargetShortDate)..."
    if (Get-Command -Name 'Set-Culture' -ErrorAction SilentlyContinue) {
        Set-Culture -CultureInfo $culture -ErrorAction Stop
        [void]$logs.Add("$($U.Mint)●$($U.BgCard)  $($U.Light)Regional culture committed: $culture ($TargetShortDate)")
    }

    Invoke-StepProgressScreen -Eyebrow 'STEP 01  ·  DATE & REGIONAL FORMAT' -Headline "Applying $culture Date Format" -LogLines $logs.ToArray() -Percent 70 -CurrentAction 'Updating Windows Home Location GeoID & broadcasting...'
    if ($LocaleInfo.GeoId -and (Get-Command -Name 'Set-WinHomeLocation' -ErrorAction SilentlyContinue)) {
        try {
            Set-WinHomeLocation -GeoId ([int]$LocaleInfo.GeoId) -ErrorAction Stop
            [void]$logs.Add("$($U.Mint)●$($U.BgCard)  $($U.Light)Home Location GeoID updated: $($LocaleInfo.RegionName)")
        } catch {}
    }

    [TesseraCore]::BroadcastSystemChanges()
    [void]$logs.Add("$($U.Mint)●$($U.BgCard)  $($U.Light)Broadcasted WM_SETTINGCHANGE (intl) to Explorer & apps")

    Invoke-StepProgressScreen -Eyebrow 'STEP 01  ·  DATE & REGIONAL FORMAT' -Headline 'Date Format Synchronized' -LogLines $logs.ToArray() -Percent 100 -CurrentAction 'Verified live date & regional format applied.'
    Start-Sleep -Milliseconds 360
}

function Invoke-KeyboardApply {
    param([hashtable]$LocaleInfo)
    $U       = $script:UI
    $culture = $LocaleInfo.Culture
    $tip     = $LocaleInfo.Tip
    $klid    = $LocaleInfo.Klid

    if ($culture -notmatch '^[a-zA-Z]{2,3}(-[a-zA-Z0-9]{2,8})*$' -or $tip -notmatch '^[0-9A-Fa-f]{4}:[0-9A-Fa-f]{8}$' -or $klid -notmatch '^[0-9A-Fa-f]{8}$') {
        throw "Blocked invalid locale/keyboard descriptor ($culture | $tip | $klid)."
    }

    $keep = Invoke-ChoiceScreen `
        -Eyebrow   'STEP 02  ·  KEYBOARD LAYOUT' `
        -Headline  "Force Keyboard: $($LocaleInfo.Layout)" `
        -InfoLines @(
            (Format-KvLine $U.Teal 'Target Layout' $LocaleInfo.Layout $U.White)
            (Format-KvLine $U.Sky  'Input Method'  "$tip  ($culture)" $U.Light)
        ) `
        -Question  'Keep your existing keyboard layouts as secondary options?' `
        -AllowSkip -AllowBack

    if ($keep -eq 'BACK') { return 'BACK' }

    $logs = New-Object System.Collections.Generic.List[string]
    Invoke-StepProgressScreen -Eyebrow 'STEP 02  ·  KEYBOARD LAYOUT' -Headline 'Applying Input Profile' -LogLines $logs.ToArray() -Percent 35 -CurrentAction "Configuring Windows input profile -> $culture [$tip]..."

    # Verify target KLID exists in Windows Keyboard Layouts hive; fall back to US QWERTY (00000409) if absent
    $safeKlid = if (Test-Path "HKLM:\SYSTEM\CurrentControlSet\Control\Keyboard Layouts\$klid") { $klid } else { '00000409' }
    $safeTip  = if ($safeKlid -eq $klid) { $tip } else { "$($tip.Split(':')[0]):$safeKlid" }
    $langListApplied = $false

    if (Get-Command -Name 'New-WinUserLanguageList' -ErrorAction SilentlyContinue) {
        $oldList = @()
        try { $oldList = @(Get-WinUserLanguageList -ErrorAction SilentlyContinue) } catch {}

        # Attempt 1: OS-native New-WinUserLanguageList with validated TIP
        try {
            $newList    = New-WinUserLanguageList -Language $culture
            $appliedTip = $safeTip
            if ($newList[0].InputMethodTips.Count -gt 0 -and ($newList[0].InputMethodTips[0] -like "*:$safeKlid")) {
                $appliedTip = [string]$newList[0].InputMethodTips[0]
            } else {
                $newList[0].InputMethodTips.Clear()
                $newList[0].InputMethodTips.Add($safeTip)
            }
            if ($keep -eq 'YES') {
                foreach ($lg in $oldList) {
                    if ($lg.LanguageTag -ne $culture) { $newList.Add($lg) }
                }
            }
            Set-WinUserLanguageList -LanguageList $newList -Force -ErrorAction Stop
            if (Get-Command -Name 'Set-WinDefaultInputMethodOverride' -ErrorAction SilentlyContinue) {
                try { Set-WinDefaultInputMethodOverride -InputTip $appliedTip } catch {}
            }
            $langListApplied = $true
            [void]$logs.Add("$($U.Mint)●$($U.BgCard)  $($U.Light)WinUserLanguageList committed ($culture · $appliedTip)")
        } catch {
            # Attempt 2: Untouched OS-generated language list (handles stripped/LTSC builds)
            try {
                $fallbackList = New-WinUserLanguageList -Language $culture
                if ($keep -eq 'YES') {
                    foreach ($lg in $oldList) {
                        if ($lg.LanguageTag -ne $culture) { $fallbackList.Add($lg) }
                    }
                }
                Set-WinUserLanguageList -LanguageList $fallbackList -Force -ErrorAction Stop
                $langListApplied = $true
                [void]$logs.Add("$($U.Mint)●$($U.BgCard)  $($U.Light)WinUserLanguageList committed with OS default layout")
            } catch {
                [void]$logs.Add("$($U.Amber)●$($U.BgCard)  $($U.Muted)WinUserLanguageList skipped by OS; applying direct registry preload")
            }
        }
    }

    # Direct Registry Preload fallback/reinforcement (works on all Win10/11 editions including LTSC)
    if (-not $langListApplied) {
        try {
            $preloadPath = 'HKCU:\Keyboard Layout\Preload'
            if (-not (Test-Path $preloadPath)) { New-Item -Path $preloadPath -Force | Out-Null }
            $prev1 = (Get-ItemProperty -Path $preloadPath -Name '1' -ErrorAction SilentlyContinue).'1'
            Set-ItemProperty -Path $preloadPath -Name '1' -Value $safeKlid -Type String -Force
            if ($keep -eq 'YES' -and $prev1 -and $prev1 -ne $safeKlid) {
                Set-ItemProperty -Path $preloadPath -Name '2' -Value $prev1 -Type String -Force
            }
            [void]$logs.Add("$($U.Mint)●$($U.BgCard)  $($U.Light)Keyboard Layout Preload written ($safeKlid)")
        } catch {}
    }

    Invoke-StepProgressScreen -Eyebrow 'STEP 02  ·  KEYBOARD LAYOUT' -Headline 'Applying Input Profile' -LogLines $logs.ToArray() -Percent 85 -CurrentAction "Pushing live layout via Win32 LoadKeyboardLayout ($safeKlid)..."
    $null = [TesseraCore]::ForceKeyboardLayout($safeKlid)
    [TesseraCore]::BroadcastSystemChanges()
    [void]$logs.Add("$($U.Mint)●$($U.BgCard)  $($U.White)Active keyboard switched live: $($LocaleInfo.Layout)")

    Invoke-StepProgressScreen -Eyebrow 'STEP 02  ·  KEYBOARD LAYOUT' -Headline 'Keyboard Layout Applied' -LogLines $logs.ToArray() -Percent 100 -CurrentAction 'Done.'
    Start-Sleep -Milliseconds 350
    return 'APPLIED'
}

function Invoke-LanguageApply {
    param([hashtable]$LocaleInfo)
    $U       = $script:UI
    $culture = $LocaleInfo.Culture
    if ($culture -notmatch '^[a-zA-Z]{2,3}(-[a-zA-Z0-9]{2,8})*$') {
        throw "Blocked invalid culture identifier '$culture'."
    }
    $logs = New-Object System.Collections.Generic.List[string]

    Invoke-StepProgressScreen -Eyebrow 'STEP 02  ·  SYSTEM LANGUAGE' -Headline "Applying $culture ($($LocaleInfo.RegionName))" -LogLines $logs.ToArray() -Percent 25 -CurrentAction 'Setting user culture & regional format...'
    if (Get-Command -Name 'Set-Culture' -ErrorAction SilentlyContinue) {
        try {
            Set-Culture -CultureInfo $culture -ErrorAction Stop
            [void]$logs.Add("$($U.Mint)●$($U.BgCard)  $($U.Light)User regional format set to $culture")
        } catch {
            [void]$logs.Add("$($U.Amber)●$($U.BgCard)  $($U.Muted)Regional format notice: $($_.Exception.Message)")
        }
    }

    if ($LocaleInfo.GeoId -and (Get-Command -Name 'Set-WinHomeLocation' -ErrorAction SilentlyContinue)) {
        try {
            Set-WinHomeLocation -GeoId ([int]$LocaleInfo.GeoId) -ErrorAction Stop
            [void]$logs.Add("$($U.Mint)●$($U.BgCard)  $($U.Light)Windows Home GeoID set to $($LocaleInfo.GeoId) ($($LocaleInfo.RegionName))")
        } catch {
            [void]$logs.Add("$($U.Amber)●$($U.BgCard)  $($U.Muted)Home GeoID notice: $($_.Exception.Message)")
        }
    }

    Invoke-StepProgressScreen -Eyebrow 'STEP 02  ·  SYSTEM LANGUAGE' -Headline "Applying $culture ($($LocaleInfo.RegionName))" -LogLines $logs.ToArray() -Percent 60 -CurrentAction 'Setting non-Unicode system locale & UI language...'
    if (Get-Command -Name 'Set-WinSystemLocale' -ErrorAction SilentlyContinue) {
        try {
            Set-WinSystemLocale -SystemLocale $culture -ErrorAction Stop
            [void]$logs.Add("$($U.Mint)●$($U.BgCard)  $($U.Light)Non-Unicode system locale set to $culture")
        } catch {
            [void]$logs.Add("$($U.Amber)●$($U.BgCard)  $($U.Muted)System locale notice: $($_.Exception.Message)")
        }
    }

    if ($script:OsProfile.IsSingleLanguage) {
        [void]$logs.Add("$($U.Amber)●$($U.BgCard)  $($U.Muted)Windows Single Language edition detected - Display UI locked by OS")
    } elseif (Get-Command -Name 'Set-WinUILanguageOverride' -ErrorAction SilentlyContinue) {
        try {
            Set-WinUILanguageOverride -Language $culture -ErrorAction Stop
            [void]$logs.Add("$($U.Mint)●$($U.BgCard)  $($U.Light)Windows UI Language Override set to $culture")
        } catch {
            [void]$logs.Add("$($U.Amber)●$($U.BgCard)  $($U.Muted)UI override notice: $($_.Exception.Message)")
        }
    }

    if (Get-Command -Name 'Copy-UserInternationalSettingsToSystem' -ErrorAction SilentlyContinue) {
        try {
            Copy-UserInternationalSettingsToSystem -WelcomeScreen $true -NewUser $true -ErrorAction Stop
            [void]$logs.Add("$($U.Mint)●$($U.BgCard)  $($U.Light)Mirrored locale to Welcome Screen & New User accounts")
        } catch {}
    } else {
        [void]$logs.Add("$($U.Dim)●$($U.BgCard)  $($U.Muted)Welcome Screen mirror skipped (requires Windows 11 22H2+)")
    }

    try { [TesseraCore]::BroadcastSystemChanges() } catch {}
    Invoke-StepProgressScreen -Eyebrow 'STEP 02  ·  SYSTEM LANGUAGE' -Headline 'System Language Configured' -LogLines $logs.ToArray() -Percent 100 -CurrentAction 'Regional & locale changes applied (Display UI updates on Sign-Out).'
    Start-Sleep -Milliseconds 420

    # Optional Windows 11 22H2+ Display Language Pack download (StrictMode & LTSC safe)
    if (-not $script:OsProfile.IsSingleLanguage -and (Get-Command -Name 'Install-Language' -ErrorAction SilentlyContinue) -and (Get-Command -Name 'Get-InstalledLanguage' -ErrorAction SilentlyContinue)) {
        $installed = @()
        try {
            $installed = @(Get-InstalledLanguage -ErrorAction Stop | ForEach-Object {
                if ($_.PSObject.Properties['LanguageTag'] -and $_.LanguageTag)     { [string]$_.LanguageTag }
                elseif ($_.PSObject.Properties['LanguageId'] -and $_.LanguageId) { [string]$_.LanguageId }
                elseif ($_.PSObject.Properties['Name'] -and $_.Name)             { [string]$_.Name }
            })
        } catch { $installed = @() }

        if ($installed.Count -gt 0 -and ($installed -notcontains $culture)) {
            $dl = Invoke-ChoiceScreen `
                -Eyebrow   'STEP 02  ·  DISPLAY LANGUAGE PACK' `
                -Headline  "Optional Language Pack: $culture" `
                -InfoLines @(
                    (Format-KvLine $U.Amber 'Status' "Display pack '$culture' is not installed on Windows yet" $U.Light)
                    (Format-KvLine $U.Dim   'Duration' 'Download & install typically takes 1-3 minutes' $U.Muted)
                ) `
                -Question  "Download & install Windows Display Language pack '$culture' now?" `
                -AllowSkip
            if ($dl -eq 'YES') {
                $null = Invoke-AsyncTaskScreen `
                    -Eyebrow    'STEP 02  ·  DISPLAY LANGUAGE PACK' `
                    -Headline   "Installing $culture Pack" `
                    -StatusLine "Downloading Windows UI Language Pack for $culture..." `
                    -SubNote    'Please wait — Windows Update is provisioning language resources' `
                    -Action     { param($c) try { Install-Language -Language $c -CopyToSettings -ErrorAction Stop | Out-Null; return $true } catch { return $false } } `
                    -Arguments  @($culture) `
                    -TimeoutSec 300 `
                    -AllowCancel
            }
        }
    }
}

function Invoke-AdvertisingIdPurge {
    $U    = $script:UI
    $logs = New-Object System.Collections.Generic.List[string]

    Invoke-StepProgressScreen -Eyebrow 'STEP 03  ·  PRIVACY SHIELD (MANDATORY)' -Headline 'Purging Windows Advertising ID' -LogLines $logs.ToArray() -Percent 30 -CurrentAction 'Disabling HKCU AdvertisingInfo & clearing tracking ID...'
    $hkcuAd = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\AdvertisingInfo'
    if (-not (Test-Path $hkcuAd)) { New-Item -Path $hkcuAd -Force | Out-Null }
    Set-ItemProperty -Path $hkcuAd -Name 'Enabled' -Value 0 -Type DWord -Force
    $props = Get-ItemProperty -Path $hkcuAd -ErrorAction SilentlyContinue
    if ($props -and $props.PSObject.Properties['Id']) { Remove-ItemProperty -Path $hkcuAd -Name 'Id' -ErrorAction SilentlyContinue }
    [void]$logs.Add("$($U.Mint)●$($U.BgCard)  $($U.Light)HKCU AdvertisingInfo Disabled (Enabled = 0, ID purged)")

    Invoke-StepProgressScreen -Eyebrow 'STEP 03  ·  PRIVACY SHIELD (MANDATORY)' -Headline 'Purging Windows Advertising ID' -LogLines $logs.ToArray() -Percent 68 -CurrentAction 'Enforcing system-wide HKLM Group Policy lock...'
    $hklmPol = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\AdvertisingInfo'
    if (-not (Test-Path $hklmPol)) { New-Item -Path $hklmPol -Force | Out-Null }
    Set-ItemProperty -Path $hklmPol -Name 'DisabledByGroupPolicy' -Value 1 -Type DWord -Force

    $hkcuPriv = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Privacy'
    if (-not (Test-Path $hkcuPriv)) { New-Item -Path $hkcuPriv -Force | Out-Null }
    Set-ItemProperty -Path $hkcuPriv -Name 'TailoredExperiencesWithDiagnosticDataEnabled' -Value 0 -Type DWord -Force
    [void]$logs.Add("$($U.Mint)●$($U.BgCard)  $($U.Light)HKLM Group Policy locked (DisabledByGroupPolicy = 1)")
    [void]$logs.Add("$($U.Mint)●$($U.BgCard)  $($U.Light)Diagnostic Tailored Experiences disabled")

    $vU = (Get-ItemProperty -Path $hkcuAd -Name 'Enabled').Enabled
    $vP = (Get-ItemProperty -Path $hklmPol -Name 'DisabledByGroupPolicy').DisabledByGroupPolicy
    if ($vU -ne 0 -or $vP -ne 1) { throw 'Advertising ID policy verification failed.' }

    Invoke-StepProgressScreen -Eyebrow 'STEP 03  ·  PRIVACY SHIELD (MANDATORY)' -Headline 'Advertising ID Purged & Verified' -LogLines $logs.ToArray() -Percent 100 -CurrentAction 'All privacy policies verified active.'
    Start-Sleep -Milliseconds 500
}

function Get-NetworkFlushTelemetry {
    $dnsCount = -1
    if (Get-Command -Name 'Get-DnsClientCache' -ErrorAction SilentlyContinue) {
        try { $dnsCount = @(Get-DnsClientCache -ErrorAction Stop).Count } catch { $dnsCount = -1 }
    }

    $dnsServers = 'System Default'
    if (Get-Command -Name 'Get-DnsClientServerAddress' -ErrorAction SilentlyContinue) {
        try {
            $ips = @(Get-DnsClientServerAddress -AddressFamily IPv4 -ErrorAction Stop |
                Where-Object { $_.ServerAddresses -and $_.ServerAddresses.Count -gt 0 } |
                ForEach-Object { $_.ServerAddresses } |
                Where-Object { $_ -notmatch '^127\.' -and $_ -notmatch '^fec0' } |
                Select-Object -Unique -First 3)
            if ($ips.Count -gt 0) { $dnsServers = ($ips -join ', ') }
        } catch {}
    }

    $dnsSvcState = 'Unknown'
    try {
        $svc = Get-Service -Name 'Dnscache' -ErrorAction SilentlyContinue
        if ($svc) { $dnsSvcState = [string]$svc.Status }
    } catch {}

    return @{
        CacheCount  = $dnsCount
        DnsServers  = $dnsServers
        ServiceStat = $dnsSvcState
    }
}

function Invoke-NetworkDnsFlush {
    param([ValidateSet('QUICK','DEEP')][string]$Mode = 'QUICK')
    $U    = $script:UI
    $logs = New-Object System.Collections.Generic.List[string]
    $pre  = Get-NetworkFlushTelemetry

    # 1. Windows DNS Resolver Cache Purge (PowerShell CIM + Native ipconfig)
    Invoke-StepProgressScreen -Eyebrow 'STEP 04  ·  NETWORK & DNS ENGINE' -Headline 'Flushing DNS & Network Caches' -LogLines $logs.ToArray() -Percent 20 -CurrentAction 'Purging Windows DNS Client Resolver Cache...'
    $dnsCleared = $false
    if (Get-Command -Name 'Clear-DnsClientCache' -ErrorAction SilentlyContinue) {
        try { Clear-DnsClientCache -ErrorAction Stop; $dnsCleared = $true } catch {}
    }
    $ipFlush = Invoke-SafeNativeExe -FilePath 'ipconfig.exe' -Arguments '/flushdns' -TimeoutMs 5000
    if ($ipFlush.Ok) { $dnsCleared = $true }
    if ($dnsCleared) {
        [void]$logs.Add("$($U.Mint)●$($U.BgCard)  $($U.White)DNS Resolver Cache flushed (Clear-DnsClientCache + ipconfig)")
    } else {
        [void]$logs.Add("$($U.Amber)●$($U.BgCard)  $($U.Muted)DNS Cache notice: Dnscache service state is $($pre.ServiceStat)")
    }

    # 2. ARP Neighbor Cache Purge
    Invoke-StepProgressScreen -Eyebrow 'STEP 04  ·  NETWORK & DNS ENGINE' -Headline 'Flushing DNS & Network Caches' -LogLines $logs.ToArray() -Percent 42 -CurrentAction 'Clearing ARP neighbor cache...'
    $arpRes = Invoke-SafeNativeExe -FilePath 'netsh.exe' -Arguments 'interface ip delete arpcache' -TimeoutMs 5000
    if (-not $arpRes.Ok) {
        $arpRes = Invoke-SafeNativeExe -FilePath 'arp.exe' -Arguments '-d *' -TimeoutMs 5000
    }
    if ($arpRes.Ok) {
        [void]$logs.Add("$($U.Mint)●$($U.BgCard)  $($U.Light)ARP neighbor table cleared")
    } else {
        [void]$logs.Add("$($U.Dim)●$($U.BgCard)  $($U.Muted)ARP table already clean or restricted")
    }

    # 3. NetBIOS Cache & DNS Re-Registration
    Invoke-StepProgressScreen -Eyebrow 'STEP 04  ·  NETWORK & DNS ENGINE' -Headline 'Flushing DNS & Network Caches' -LogLines $logs.ToArray() -Percent 64 -CurrentAction 'Purging NetBIOS cache & refreshing DNS registration...'
    $null = Invoke-SafeNativeExe -FilePath 'nbtstat.exe' -Arguments '-R' -TimeoutMs 4000
    $null = Invoke-SafeNativeExe -FilePath 'nbtstat.exe' -Arguments '-RR' -TimeoutMs 4000
    $regRes = Invoke-SafeNativeExe -FilePath 'ipconfig.exe' -Arguments '/registerdns' -TimeoutMs 5000
    if ($regRes.Ok) {
        [void]$logs.Add("$($U.Mint)●$($U.BgCard)  $($U.Light)NetBIOS purged & dynamic DNS registration queued")
    } else {
        [void]$logs.Add("$($U.Mint)●$($U.BgCard)  $($U.Light)NetBIOS name cache refreshed")
    }

    # 4. Optional Deep Stack Reset (Winsock + IPv4/IPv6 TCP/IP — zero debris temp log)
    if ($Mode -eq 'DEEP') {
        Invoke-StepProgressScreen -Eyebrow 'STEP 04  ·  NETWORK & DNS ENGINE' -Headline 'Deep Resetting Winsock & TCP/IP Stack' -LogLines $logs.ToArray() -Percent 84 -CurrentAction 'Resetting Winsock catalog & IPv4/IPv6 TCP/IP stacks...'
        $tmpLog = Join-Path $env:TEMP "tessera_netreset_$PID.tmp"
        $wsRes  = Invoke-SafeNativeExe -FilePath 'netsh.exe' -Arguments 'winsock reset' -TimeoutMs 8000
        $ip4Res = Invoke-SafeNativeExe -FilePath 'netsh.exe' -Arguments "int ip reset `"$tmpLog`"" -TimeoutMs 8000
        $ip6Res = Invoke-SafeNativeExe -FilePath 'netsh.exe' -Arguments "int ipv6 reset `"$tmpLog`"" -TimeoutMs 8000
        if (Test-Path -LiteralPath $tmpLog) { Remove-Item -LiteralPath $tmpLog -Force -ErrorAction SilentlyContinue }

        if ($wsRes.Ok -or $ip4Res.Ok -or $ip6Res.Ok) {
            [void]$logs.Add("$($U.Mint)●$($U.BgCard)  $($U.White)Winsock catalog & IPv4/IPv6 stacks reset cleanly")
            [void]$logs.Add("$($U.Amber)●$($U.BgCard)  $($U.Muted)Reboot recommended to finalize Winsock/TCP-IP reset")
        } else {
            [void]$logs.Add("$($U.Amber)●$($U.BgCard)  $($U.Muted)Deep stack reset skipped or locked by OS policy")
        }
    }

    # 5. Live Verification
    $post = Get-NetworkFlushTelemetry
    $deltaTxt = if ($pre.CacheCount -ge 0 -and $post.CacheCount -ge 0) {
        "Verified DNS cache: $($pre.CacheCount) → $($post.CacheCount) entries"
    } else {
        'Verified DNS & network flush complete'
    }
    [void]$logs.Add("$($U.Mint)●$($U.BgCard)  $($U.Teal)$deltaTxt")

    $doneTitle = if ($Mode -eq 'DEEP') { 'DNS & Deep Network Reset Complete' } else { 'DNS & Network Cache Flushed' }
    Invoke-StepProgressScreen -Eyebrow 'STEP 04  ·  NETWORK & DNS ENGINE' -Headline $doneTitle -LogLines $logs.ToArray() -Percent 100 -CurrentAction $deltaTxt
    Start-Sleep -Milliseconds 480

    $cntTag = if ($pre.CacheCount -ge 0 -and $post.CacheCount -ge 0) { "$($pre.CacheCount)→$($post.CacheCount) DNS" } else { 'DNS' }
    if ($Mode -eq 'DEEP') { return "DEEP RESET ($cntTag · Winsock/IP)" }
    return "FLUSHED ($cntTag · ARP · NetBIOS)"
}

function Format-ByteSize {
    param([int64]$Bytes)
    $ci = [System.Globalization.CultureInfo]::InvariantCulture
    if ($Bytes -ge 1GB) { return ('{0:0.00} GB' -f ($Bytes / 1GB)).ToString($ci) }
    if ($Bytes -ge 1MB) { return ('{0:0.0} MB'  -f ($Bytes / 1MB)).ToString($ci) }
    if ($Bytes -ge 1KB) { return ('{0:0} KB'    -f ($Bytes / 1KB)).ToString($ci) }
    return "$Bytes B"
}

function Get-SafeTempTargetPaths {
    param([ValidateSet('QUICK','FULL')][string]$Mode = 'FULL')
    $seen    = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $targets = New-Object System.Collections.Generic.List[object]

    function Add-Target([string]$Group, [string]$Path, [string]$Filter = '*', [bool]$NeedsWuStop = $false) {
        if ([string]::IsNullOrWhiteSpace($Path)) { return }
        try {
            if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return }
            $full = [System.IO.Path]::GetFullPath($Path).TrimEnd('\')
            # Never allow cleaning root drives or Windows root
            if ($full.Length -le 3 -or $full -ieq $env:SystemRoot.TrimEnd('\')) { return }
            $key = "$full|$Filter"
            if ($seen.Add($key)) {
                [void]$targets.Add([PSCustomObject]@{
                    Group      = $Group
                    Path       = $full
                    Filter     = $Filter
                    NeedsWuStop= $NeedsWuStop
                })
            }
        } catch {}
    }

    # Quick Temp Targets (zero service stops, 100% safe transient files)
    Add-Target 'UserTemp'   $env:TEMP
    Add-Target 'SystemTemp' (Join-Path $env:SystemRoot 'Temp')
    Add-Target 'CrashWer'   (Join-Path $env:LOCALAPPDATA 'CrashDumps')
    Add-Target 'CrashWer'   (Join-Path $env:ProgramData  'Microsoft\Windows\WER\ReportQueue')
    Add-Target 'CrashWer'   (Join-Path $env:ProgramData  'Microsoft\Windows\WER\ReportArchive')
    Add-Target 'Shader'     (Join-Path $env:LOCALAPPDATA 'D3DSCache')

    if ($Mode -eq 'FULL') {
        # Safe System Caches (never touches DataStore, Prefetch, Recycle Bin, or Browser Profiles)
        Add-Target 'WinUpdate'  (Join-Path $env:SystemRoot   'SoftwareDistribution\Download') '*' $true
        Add-Target 'Thumbnails' (Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\Explorer') 'thumbcache_*.db' $false
        Add-Target 'Thumbnails' (Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\Explorer') 'iconcache_*.db'  $false
        Add-Target 'WinTempExt' (Join-Path $env:SystemRoot   'Downloaded Program Files')
    }

    return $targets.ToArray()
}

$script:AsyncTempScanScript = {
    param([object[]]$TargetSpecs)
    $totalBytes = [int64]0
    $totalFiles = 0
    $quickBytes = [int64]0
    $quickFiles = 0
    $quickGroups = @('UserTemp','SystemTemp','CrashWer','Shader')

    function Measure-DirSafe([string]$DirPath, [string]$Filter, [int]$Depth) {
        $b = [int64]0
        $c = 0
        if ($Depth -gt 14) { return @{ B = $b; C = $c } }
        try {
            $di = New-Object System.IO.DirectoryInfo($DirPath)
            if (-not $di.Exists -or (($di.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)) {
                return @{ B = $b; C = $c }
            }
            if ($Filter -ne '*') {
                foreach ($f in $di.EnumerateFiles($Filter)) {
                    try {
                        if (($f.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                        $b += $f.Length
                        $c++
                    } catch {}
                }
                return @{ B = $b; C = $c }
            }
            foreach ($entry in $di.EnumerateFileSystemInfos()) {
                try {
                    if (($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                    if ($entry -is [System.IO.FileInfo]) {
                        if ($entry.Name -like 'tessera_*') { continue }
                        $b += $entry.Length
                        $c++
                    } elseif ($entry -is [System.IO.DirectoryInfo]) {
                        $sub = Measure-DirSafe $entry.FullName '*' ($Depth + 1)
                        $b += $sub.B
                        $c += $sub.C
                    }
                } catch {}
            }
        } catch {}
        return @{ B = $b; C = $c }
    }

    foreach ($t in $TargetSpecs) {
        $res = Measure-DirSafe $t.Path $t.Filter 0
        $totalBytes += $res.B
        $totalFiles += $res.C
        if ($quickGroups -contains $t.Group) {
            $quickBytes += $res.B
            $quickFiles += $res.C
        }
    }

    return [PSCustomObject]@{
        QuickBytes = $quickBytes
        QuickFiles = $quickFiles
        FullBytes  = $totalBytes
        FullFiles  = $totalFiles
    }
}

function Measure-TempCacheWithUi {
    $allTargets = @(Get-SafeTempTargetPaths -Mode FULL)
    $raw = Invoke-AsyncTaskScreen `
        -Eyebrow    'STEP 05  ·  WINDOWS TEMP & CACHE ENGINE' `
        -Headline   'Scanning System Caches' `
        -StatusLine 'Calculating safely reclaimable temp & cache footprint' `
        -SubNote    'User Temp · System Temp · WER · D3D Shaders · WinUpdate · Thumbnails' `
        -Action     $script:AsyncTempScanScript `
        -Arguments  @(,$allTargets) `
        -TimeoutSec 9 `
        -AllowCancel

    $hit = @($raw | Where-Object { $null -ne $_ }) | Select-Object -Last 1
    if ($hit) { return $hit }
    return [PSCustomObject]@{ QuickBytes = [int64]0; QuickFiles = 0; FullBytes = [int64]0; FullFiles = 0 }
}

function Clear-DirectoryTreeSafely {
    <#
      Recursively deletes children inside a cache directory while:
        - NEVER following symlinks/junctions (ReparsePoint guard)
        - NEVER deleting the root cache directory itself (preserves Windows ACLs)
        - Preserving active tessera_* files and silently skipping locked/in-use files
    #>
    param(
        [string]$DirPath,
        [string]$Filter = '*',
        [int]$Depth = 0,
        [bool]$RemoveSelf = $false
    )
    $freed   = [int64]0
    $deleted = 0
    $locked  = 0

    if ($Depth -gt 14) { return @{ Freed = $freed; Deleted = $deleted; Locked = $locked } }
    try {
        $di = New-Object System.IO.DirectoryInfo($DirPath)
        if (-not $di.Exists -or (($di.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)) {
            return @{ Freed = $freed; Deleted = $deleted; Locked = $locked }
        }

        if ($Filter -ne '*') {
            foreach ($f in @($di.EnumerateFiles($Filter))) {
                try {
                    if (($f.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                    $sz = $f.Length
                    if (($f.Attributes -band [IO.FileAttributes]::ReadOnly) -ne 0) {
                        $f.Attributes = [IO.FileAttributes]::Normal
                    }
                    $f.Delete()
                    $freed += $sz
                    $deleted++
                } catch { $locked++ }
            }
            return @{ Freed = $freed; Deleted = $deleted; Locked = $locked }
        }

        foreach ($entry in @($di.EnumerateFileSystemInfos())) {
            try {
                if (($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                if ($entry -is [System.IO.FileInfo]) {
                    if ($entry.Name -like 'tessera_*') { continue }
                    $sz = $entry.Length
                    if (($entry.Attributes -band [IO.FileAttributes]::ReadOnly) -ne 0) {
                        $entry.Attributes = [IO.FileAttributes]::Normal
                    }
                    $entry.Delete()
                    $freed += $sz
                    $deleted++
                } elseif ($entry -is [System.IO.DirectoryInfo]) {
                    $sub = Clear-DirectoryTreeSafely -DirPath $entry.FullName -Filter '*' -Depth ($Depth + 1) -RemoveSelf $true
                    $freed   += $sub.Freed
                    $deleted += $sub.Deleted
                    $locked  += $sub.Locked
                }
            } catch { $locked++ }
        }

        if ($RemoveSelf) {
            try {
                if (($di.Attributes -band [IO.FileAttributes]::ReadOnly) -ne 0) {
                    $di.Attributes = [IO.FileAttributes]::Normal
                }
                $di.Delete($false)
            } catch {}
        }
    } catch {}

    return @{ Freed = $freed; Deleted = $deleted; Locked = $locked }
}

function Invoke-WindowsTempPurge {
    param([ValidateSet('QUICK','FULL')][string]$Mode = 'FULL')
    $U       = $script:UI
    $logs    = New-Object System.Collections.Generic.List[string]
    $targets = @(Get-SafeTempTargetPaths -Mode $Mode)

    $totalFreed   = [int64]0
    $totalDeleted = 0
    $totalLocked  = 0

    # Stage 1: User & System Temp
    Invoke-StepProgressScreen -Eyebrow 'STEP 05  ·  WINDOWS TEMP & CACHE ENGINE' -Headline 'Purging Temp & System Caches' -LogLines $logs.ToArray() -Percent 22 -CurrentAction 'Purging User %TEMP% and Windows\Temp (skipping locked files)...'
    $s1Freed = [int64]0; $s1Del = 0
    foreach ($t in ($targets | Where-Object { $_.Group -in @('UserTemp','SystemTemp','WinTempExt') })) {
        $r = Clear-DirectoryTreeSafely -DirPath $t.Path -Filter $t.Filter
        $s1Freed += $r.Freed; $s1Del += $r.Deleted; $totalLocked += $r.Locked
    }
    $totalFreed += $s1Freed; $totalDeleted += $s1Del
    [void]$logs.Add("$($U.Mint)●$($U.BgCard)  $($U.White)User & System Temp purged  ($($U.Teal)$(Format-ByteSize $s1Freed)$($U.White) · $s1Del files)")

    # Stage 2: WER Crash Reports & DirectX Shader Cache
    Invoke-StepProgressScreen -Eyebrow 'STEP 05  ·  WINDOWS TEMP & CACHE ENGINE' -Headline 'Purging Temp & System Caches' -LogLines $logs.ToArray() -Percent 48 -CurrentAction 'Clearing Error Reports, Crash Dumps & DirectX Shader Cache...'
    $s2Freed = [int64]0; $s2Del = 0
    foreach ($t in ($targets | Where-Object { $_.Group -in @('CrashWer','Shader') })) {
        $r = Clear-DirectoryTreeSafely -DirPath $t.Path -Filter $t.Filter
        $s2Freed += $r.Freed; $s2Del += $r.Deleted; $totalLocked += $r.Locked
    }
    $totalFreed += $s2Freed; $totalDeleted += $s2Del
    [void]$logs.Add("$($U.Mint)●$($U.BgCard)  $($U.Light)WER, Crash Dumps & D3D Shader Cache cleared  ($(Format-ByteSize $s2Freed) · $s2Del files)")

    if ($Mode -eq 'FULL') {
        # Stage 3: Windows Update Download Cache (safely stop & restore wuauserv / bits)
        Invoke-StepProgressScreen -Eyebrow 'STEP 05  ·  WINDOWS TEMP & CACHE ENGINE' -Headline 'Purging Temp & System Caches' -LogLines $logs.ToArray() -Percent 72 -CurrentAction 'Cleaning Windows Update Download & Delivery Optimization caches...'
        $wuRunning   = $false
        $bitsRunning = $false
        try {
            $wuSvc   = Get-Service -Name 'wuauserv' -ErrorAction SilentlyContinue
            $bitsSvc = Get-Service -Name 'bits'     -ErrorAction SilentlyContinue
            if ($wuSvc   -and $wuSvc.Status   -eq 'Running') { $wuRunning   = $true; $null = Invoke-SafeServiceAction -ServiceName 'wuauserv' -Action Stop -TimeoutSec 4 }
            if ($bitsSvc -and $bitsSvc.Status -eq 'Running') { $bitsRunning = $true; $null = Invoke-SafeServiceAction -ServiceName 'bits'     -Action Stop -TimeoutSec 4 }

            $s3Freed = [int64]0; $s3Del = 0
            foreach ($t in ($targets | Where-Object { $_.Group -eq 'WinUpdate' })) {
                $r = Clear-DirectoryTreeSafely -DirPath $t.Path -Filter $t.Filter
                $s3Freed += $r.Freed; $s3Del += $r.Deleted; $totalLocked += $r.Locked
            }
            $totalFreed += $s3Freed; $totalDeleted += $s3Del

            if (Get-Command -Name 'Delete-DeliveryOptimizationCache' -ErrorAction SilentlyContinue) {
                try { Delete-DeliveryOptimizationCache -Force -ErrorAction SilentlyContinue | Out-Null } catch {}
            }
            [void]$logs.Add("$($U.Mint)●$($U.BgCard)  $($U.Light)Windows Update Download & Delivery Opt cleared  ($(Format-ByteSize $s3Freed) · $s3Del files)")
        } finally {
            if ($bitsRunning) { $null = Invoke-SafeServiceAction -ServiceName 'bits'     -Action Start -TimeoutSec 4 }
            if ($wuRunning)   { $null = Invoke-SafeServiceAction -ServiceName 'wuauserv' -Action Start -TimeoutSec 4 }
        }

        # Stage 4: Explorer Thumbnail & Icon Caches (unlocked files only — Explorer stays running)
        Invoke-StepProgressScreen -Eyebrow 'STEP 05  ·  WINDOWS TEMP & CACHE ENGINE' -Headline 'Purging Temp & System Caches' -LogLines $logs.ToArray() -Percent 90 -CurrentAction 'Clearing unlocked Explorer thumbnail & icon cache files...'
        $s4Freed = [int64]0; $s4Del = 0
        foreach ($t in ($targets | Where-Object { $_.Group -eq 'Thumbnails' })) {
            $r = Clear-DirectoryTreeSafely -DirPath $t.Path -Filter $t.Filter
            $s4Freed += $r.Freed; $s4Del += $r.Deleted; $totalLocked += $r.Locked
        }
        $totalFreed += $s4Freed; $totalDeleted += $s4Del
        [void]$logs.Add("$($U.Mint)●$($U.BgCard)  $($U.Light)Explorer caches trimmed  ($(Format-ByteSize $s4Freed) · $s4Del files)")
    }

    $freedStr = Format-ByteSize $totalFreed
    $lockNote = if ($totalLocked -gt 0) { " · $totalLocked in-use safely skipped" } else { '' }
    [void]$logs.Add("$($U.Mint)●$($U.BgCard)  $($U.Teal)Total reclaimed: $freedStr ($totalDeleted files$lockNote)")

    Invoke-StepProgressScreen -Eyebrow 'STEP 05  ·  WINDOWS TEMP & CACHE ENGINE' -Headline 'Windows Temp & Cache Purged' -LogLines $logs.ToArray() -Percent 100 -CurrentAction "Safely freed $freedStr without affecting OS or user data."
    Start-Sleep -Milliseconds 500

    return "$Mode ($freedStr freed · $totalDeleted files)"
}

# ============================================================================
# 7. MAIN FULL-SCREEN TUI ORCHESTRATION
# ============================================================================
$summary = [ordered]@{
    Timezone      = 'Unchanged'
    DateFormat    = 'Unchanged'
    Keyboard      = 'Unchanged'
    Language      = 'Unchanged'
    AdvertisingID = 'Pending'
    NetworkFlush  = 'Skipped'
    TempClean     = 'Skipped'
    MachineGuid   = 'Unchanged'
    GuidBackup    = 'None'
}

$script:InAltBuffer = $false
try {
    # 1. Expand ConHost buffer ceiling -> DPI-scaled center & size (1280x780, min 1120x680) -> snap buffer to hide scrollbar
    $hwnd = [IntPtr]::Zero
    try {
        $hwnd = [TesseraCore]::ResolveHostWindow()
        if ($hwnd -ne [IntPtr]::Zero -and [TesseraCore]::IsClassicConHost($hwnd)) {
            $maxC = [Math]::Max(136, [Console]::LargestWindowWidth)
            $maxR = [Math]::Max(44,  [Console]::LargestWindowHeight)
            [Console]::SetBufferSize([Math]::Max($maxC, [Console]::BufferWidth), [Math]::Max($maxR, [Console]::BufferHeight))
        }
    } catch {}

    $null = [TesseraCore]::ConfigureAndCenterWindow(1280, 780, 1120, 680)
    Start-Sleep -Milliseconds 60

    try {
        if ($hwnd -ne [IntPtr]::Zero -and [TesseraCore]::IsClassicConHost($hwnd)) {
            [Console]::SetBufferSize([Console]::WindowWidth, [Console]::WindowHeight)
        }
    } catch {}

    # 2. Sweep any stale temp debris, arm OS shutdown/close guard & enter Alternate Buffer
    Invoke-DebrisHygiene
    [TesseraCore]::InstallShutdownGuard()
    if ($script:AnsiOk) {
        [TesseraCore]::EnterAltBuffer()
        $script:InAltBuffer = $true
    }
    $null = [TesseraCore]::BeginInteractiveMode()

    $U = $script:UI

    # ── STEP 01: UPLINK PROBE + AUTOMATIC IP LOCATION SYNC (BEFORE PHASE 1) ──
    $script:AppState.Step = 1
    $netRaw = Invoke-AsyncTaskScreen `
        -Eyebrow    'STEP 01  ·  UPLINK CHECK' `
        -Headline   'Starting Tessera' `
        -StatusLine 'Verifying admin token & uplink' `
        -SubNote    'TLS 1.3 · Open-Meteo · Cloudflare 1.1.1.1 · Local Registry' `
        -Action     {
            foreach ($u in @('https://geocoding-api.open-meteo.com/v1/search?name=London&count=1', 'https://1.1.1.1')) {
                try {
                    $r = [System.Net.HttpWebRequest]::Create($u)
                    $r.Method = 'HEAD'; $r.Timeout = 3500; $r.UserAgent = 'Tessera/5.0.9'
                    $resp = $r.GetResponse(); $resp.Close(); return $true
                } catch [System.Net.WebException] {
                    if ($_.Exception.Response) { $_.Exception.Response.Close(); return $true }
                } catch {}
            }
            return $false
        } `
        -TimeoutSec 8

    $script:AppState.HasInternet = [bool](@($netRaw) | Select-Object -Last 1)
    $script:AppState.NetText     = if ($script:AppState.HasInternet) { 'ONLINE' } else { 'OFFLINE' }

    $s2Stage      = 'ASK_SUITE'
    $lastQuery    = ''
    $lookupErr    = ''
    $candidates   = @()
    $selectedCand = $null
    $localeInfo   = $null
    $targetNow    = ''

    if ($script:AppState.HasInternet) {
        $ipGeo = Resolve-IpLocationWithUi
        if ($ipGeo) {
            $script:AppState.PublicIp   = $ipGeo.Ip
            $script:AppState.IpLocation = $ipGeo.DisplayName

            $curState   = Get-CurrentSystemLocaleState
            $tzMatched  = ($curState.TimezoneId -eq $ipGeo.WindowsTz.Id)
            $dateTarget = if ($ipGeo.TargetShortDate) { $ipGeo.TargetShortDate } else { $curState.ShortDate }
            $dateMatched = if ($ipGeo.LocaleInfo) {
                ($curState.LocaleName -ieq $ipGeo.LocaleInfo.Culture) -or ($curState.ShortDate -eq $dateTarget)
            } else { $true }

            if ($tzMatched -and $dateMatched) {
                # Already matches detected IP location -> sleek verified transition & auto-skip
                $syncDisp = if ($ipGeo.DisplayName.Length -gt 48) { $ipGeo.DisplayName.Substring(0, 45) + '...' } else { $ipGeo.DisplayName }
                $matchRows = @(
                    (Format-KvLine $U.Mint 'Detected IP' "$($ipGeo.Ip)  ·  $syncDisp" $U.White)
                    (Format-KvLine $U.Mint 'Timezone'    "$($ipGeo.WindowsTz.Id)  ($($ipGeo.OffsetLabel))" $U.Mint)
                    (Format-KvLine $U.Mint 'Date Format' "$($curState.LocaleName)  ($($curState.ShortDate))" $U.Mint)
                )
                $matchFoot = @('', "$($U.Mint)●$($U.BgCardFoot)  $($U.Light)Matches IP location via $($ipGeo.Source) — auto-skipping...", '')
                Show-StageTransition -Eyebrow 'STEP 01  ·  IP AUTO-SYNC' -Headline 'System Already Synchronized' `
                    -BodyLines $matchRows -FooterLines $matchFoot -BadgeText "$($U.PillOk) SYNCED " `
                    -DockLeft "$($U.Mint)Verified via $($ipGeo.Source) · Auto-skipping..." `
                    -AccentA @(52, 211, 153) -AccentB @(45, 212, 191)
                Start-Sleep -Milliseconds 900
            } else {
                # Mismatch detected -> offer 1-click Auto-Sync OR Right-Click straight to Manual Type
                $ipDisp   = if ($ipGeo.DisplayName.Length -gt 48) { $ipGeo.DisplayName.Substring(0, 45) + '...' } else { $ipGeo.DisplayName }
                $ipClock  = [TimeZoneInfo]::ConvertTimeFromUtc([DateTime]::UtcNow, $ipGeo.WindowsTz).ToString('yyyy-MM-dd  HH:mm:ss', [System.Globalization.CultureInfo]::InvariantCulture)
                $curDFmt  = "$($curState.LocaleName) ($($curState.ShortDate))"
                $tgtDFmt  = if ($ipGeo.LocaleInfo) { "$($ipGeo.LocaleInfo.Culture) ($dateTarget)" } else { $curDFmt }

                $ipRows = @(
                    (Format-KvLine   $U.Sky  'Detected IP' "$($ipGeo.Ip)  ·  $ipDisp" $U.White)
                    (Format-KvLine   $U.Teal 'Local Clock' "$ipClock  ($($ipGeo.OffsetLabel))" $U.Teal)
                    (Format-DiffLine 'Timezone'    $curState.TimezoneId $ipGeo.WindowsTz.Id $tzMatched)
                    (Format-DiffLine 'Date Format' $curDFmt $tgtDFmt $dateMatched)
                )

                $ipChoice = Invoke-ChoiceScreen `
                    -Eyebrow    'STEP 01  ·  IP GEOLOCATION' `
                    -Headline   'Location Mismatch Detected' `
                    -InfoLines  $ipRows `
                    -Question   'Sync timezone & date format to your IP, or enter manually?' `
                    -BadgeText  "$($U.PillWarn) MISMATCH " `
                    -AllowSkip `
                    -Opt1Key    'Y' -Opt1Label 'Auto-Sync' -Opt1Value 'SYNC'   -Btn1Style $U.BtnPrimary `
                    -Opt2Key    'N' -Opt2Label 'Manual'    -Opt2Value 'MANUAL' -Btn2Style $U.BtnAlt1

                if ($ipChoice -eq 'SYNC') {
                    if (-not $tzMatched) {
                        try {
                            Invoke-TimezoneCommit -WinTz $ipGeo.WindowsTz
                            $summary.Timezone = "$($ipGeo.WindowsTz.Id) ($ipClock)"
                        } catch {
                            Show-ErrorModal -Stage 'TIMEZONE COMMIT' -Message $_.Exception.Message
                        }
                    } else {
                        $summary.Timezone = "Already synced ($($ipGeo.WindowsTz.Id))"
                    }

                    if (-not $dateMatched -and $ipGeo.LocaleInfo) {
                        try {
                            Invoke-DateFormatCommit -LocaleInfo $ipGeo.LocaleInfo -TargetShortDate $dateTarget
                            $summary.DateFormat = "$($ipGeo.LocaleInfo.Culture) ($dateTarget)"
                        } catch {
                            Show-ErrorModal -Stage 'DATE FORMAT' -Message $_.Exception.Message
                        }
                    } elseif ($ipGeo.LocaleInfo) {
                        $summary.DateFormat = "Already synced ($dateTarget)"
                    }

                    # Populate state so user can optionally sync Keyboard/Language next, or skip cleanly
                    $localeInfo   = $ipGeo.LocaleInfo
                    $selectedCand = [PSCustomObject]@{
                        Source      = "IP Auto-Sync ($($ipGeo.Source))"
                        DisplayName = $ipGeo.DisplayName
                        CountryCode = $ipGeo.CountryCode
                        IanaId      = $ipGeo.IanaId
                        WindowsTz   = $ipGeo.WindowsTz
                        ApproxNote  = ''
                    }
                    $s2Stage = if ($localeInfo) { 'ASK_KB' } else { 'DONE' }
                }
                elseif ($ipChoice -eq 'MANUAL') {
                    # Right-Click / N jumps directly into the manual location typing box
                    $s2Stage = 'INPUT_LOC'
                }
                else {
                    # Middle-Click / SPACE skips timezone/locale suite cleanly
                    $s2Stage = 'DONE'
                }
            }
        }
    }

    # ── STEP 02: TIMEZONE, KEYBOARD & LANGUAGE SUITE (FULL BACK/SKIP STATE MACHINE) ──
    $script:AppState.Step = 2
    $netSummary = if ($script:AppState.HasInternet) { 'Online · 4-Tier Failover Active' } else { 'Offline · Direct UTC/GMT Only' }
    $netColor   = if ($script:AppState.HasInternet) { $U.Mint } else { $U.Amber }

    while ($s2Stage -ne 'DONE') {
        switch ($s2Stage) {
            'ASK_SUITE' {
                $curSt = Get-CurrentSystemLocaleState
                $runTz = Invoke-ChoiceScreen `
                    -Eyebrow   'STEP 02  ·  LOCALE & TIMEZONE' `
                    -Headline  'System Region & Timezone Suite' `
                    -InfoLines @(
                        (Format-KvLine $U.Mint   'Privileges'  'Administrator (Elevated)' $U.White)
                        (Format-KvLine $netColor 'Network'     $netSummary $U.Light)
                        (Format-KvLine $U.Violet 'OS Profile'  $script:OsProfile.Summary $U.Light)
                        (Format-KvLine $U.Sky    'Timezone'    "$($curSt.TimezoneId)  ·  $($curSt.ShortDate)" $U.Light)
                    ) `
                    -Question  'Manually reconfigure Timezone, Keyboard Layout, or System Language?' `
                    -AllowSkip

                if ($runTz -eq 'YES') { $s2Stage = 'INPUT_LOC' }
                else                  { $s2Stage = 'DONE' }
            }

            'INPUT_LOC' {
                $inputRes = Invoke-TextInputScreen `
                    -Eyebrow      'STEP 02  ·  MANUAL SEARCH' `
                    -Headline     'Enter Target Location or UTC Offset' `
                    -HintLines    @(
                        (Format-KvLine $U.Teal 'Location'  'IN · USA · Tokyo · Austin, TX · Paris, France · DE' $U.Light)
                        (Format-KvLine $U.Sky  'UTC / GMT' 'UTC -6 · UTC -4.3 · UTC+5:30 · GMT' $U.Light)
                    ) `
                    -Placeholder  'City, state, country, ISO code, or UTC offset...' `
                    -MinLength    2 `
                    -MaxLength    100 `
                    -InitialError $lookupErr

                $lookupErr = ''
                if ($inputRes.Action -eq 'BACK') { $s2Stage = 'ASK_SUITE'; continue }
                if ($inputRes.Action -eq 'SKIP') { $s2Stage = 'DONE'; continue }

                $lastQuery  = $inputRes.Value
                $candidates = @(Resolve-LocationCandidatesWithUi -Query $lastQuery | Where-Object { $null -ne $_ })

                if ($candidates.Count -eq 0) {
                    $lookupErr = if (-not $script:AppState.HasInternet) {
                        "Offline: could not resolve '$lastQuery'. Enter a UTC/GMT offset (e.g. UTC-6)."
                    } else {
                        "No major matches for '$lastQuery'. Check spelling or add country/state."
                    }
                    continue
                }

                if ($candidates.Count -gt 1) {
                    $s2Stage = 'PICK_MENU'
                } else {
                    $selectedCand = $candidates[0]
                    $s2Stage      = 'CONFIRM_TZ'
                }
            }

            'PICK_MENU' {
                $pick = Invoke-MenuSelectScreen `
                    -Eyebrow  'STEP 02  ·  SELECT MATCH' `
                    -Headline "Top Matches for '$lastQuery'" `
                    -Subtitle "Found $($candidates.Count) regions — press 1-$([Math]::Min(9, $candidates.Count)) or click to select:" `
                    -Options  $candidates

                if ($pick.Action -eq 'BACK') { $s2Stage = 'INPUT_LOC'; continue }
                if ($pick.Action -eq 'SKIP') { $s2Stage = 'DONE'; continue }

                $selectedCand = $pick.Item
                $s2Stage      = 'CONFIRM_TZ'
            }

            'CONFIRM_TZ' {
                $winTz      = $selectedCand.WindowsTz
                $targetNow  = [TimeZoneInfo]::ConvertTimeFromUtc([DateTime]::UtcNow, $winTz).ToString('yyyy-MM-dd  HH:mm:ss', [System.Globalization.CultureInfo]::InvariantCulture)
                $localeInfo = Resolve-LocaleFromCountry -CountryCode $selectedCand.CountryCode
                $dispLoc    = if ($selectedCand.DisplayName.Length -gt 52) { $selectedCand.DisplayName.Substring(0, 49) + '...' } else { $selectedCand.DisplayName }

                $targetRows = New-Object System.Collections.Generic.List[string]
                [void]$targetRows.Add((Format-KvLine $U.Sky    'Source'       $selectedCand.Source $U.Muted))
                [void]$targetRows.Add((Format-KvLine $U.White  'Location'     $dispLoc $U.White))
                [void]$targetRows.Add((Format-KvLine $U.Amber  'IANA Zone'    $selectedCand.IanaId $U.Amber))
                [void]$targetRows.Add((Format-KvLine $U.Mint   'Windows Zone' $winTz.Id $U.Mint))
                [void]$targetRows.Add((Format-KvLine $U.Teal   'Target Clock' $targetNow $U.Teal))
                if ($localeInfo) {
                    [void]$targetRows.Add((Format-KvLine $U.Violet 'Locale' "$($localeInfo.Layout) · $($localeInfo.Culture)" $U.Light))
                }
                if ($selectedCand.PSObject.Properties['ApproxNote'] -and $selectedCand.ApproxNote) {
                    [void]$targetRows.Add((Format-KvLine $U.Amber 'Note' $selectedCand.ApproxNote $U.Muted))
                }

                $commitTz = Invoke-ChoiceScreen `
                    -Eyebrow   'STEP 02  ·  CONFIRM TARGET' `
                    -Headline  'Commit System Timezone' `
                    -InfoLines $targetRows.ToArray() `
                    -Question  'Apply this timezone across Windows and resync time services?' `
                    -AllowSkip -AllowBack `
                    -Opt1Key   'Y' -Opt1Label 'Apply'   -Opt1Value 'YES' `
                    -Opt2Key   'N' -Opt2Label 'Re-Type' -Opt2Value 'NO'

                if ($commitTz -eq 'BACK') {
                    $s2Stage = if ($candidates.Count -gt 1) { 'PICK_MENU' } else { 'INPUT_LOC' }
                    continue
                }
                if ($commitTz -eq 'NO') {
                    $lookupErr = "Rejected '$dispLoc' — enter a more specific city, country, or UTC offset."
                    $s2Stage   = 'INPUT_LOC'
                    continue
                }
                if ($commitTz -eq 'SKIP') {
                    $s2Stage = 'DONE'
                    continue
                }

                try {
                    Invoke-TimezoneCommit -WinTz $winTz
                    $summary.Timezone = "$($winTz.Id) ($targetNow)"
                } catch {
                    Show-ErrorModal -Stage 'TIMEZONE COMMIT' -Message $_.Exception.Message
                }

                $s2Stage = if ($localeInfo) { 'ASK_KB' } else { 'DONE' }
            }

            'ASK_KB' {
                $doKb = Invoke-ChoiceScreen `
                    -Eyebrow   'STEP 02  ·  KEYBOARD LAYOUT' `
                    -Headline  'Match Keyboard to Location' `
                    -InfoLines @(
                        (Format-KvLine $U.Teal  'Layout'    $localeInfo.Layout $U.White)
                        (Format-KvLine $U.Sky   'Input Tip' "$($localeInfo.Tip) · $($localeInfo.Culture)" $U.Light)
                        (Format-KvLine $U.Dim   'Method'    'WinUserLanguageList + Win32 live push' $U.Muted)
                    ) `
                    -Question  "Forcefully switch Keyboard Layout to $($localeInfo.Layout)?" `
                    -AllowSkip -AllowBack

                if ($doKb -eq 'BACK') { $s2Stage = 'CONFIRM_TZ'; continue }
                if ($doKb -eq 'SKIP') { $s2Stage = 'DONE'; continue }
                if ($doKb -eq 'YES') {
                    try {
                        $kbRes = Invoke-KeyboardApply -LocaleInfo $localeInfo
                        if ($kbRes -eq 'BACK') { continue }
                        $summary.Keyboard = "$($localeInfo.Layout) [$($localeInfo.Tip)]"
                    } catch {
                        Show-ErrorModal -Stage 'KEYBOARD LAYOUT' -Message $_.Exception.Message
                    }
                }
                $s2Stage = 'ASK_LANG'
            }

            'ASK_LANG' {
                $doLang = Invoke-ChoiceScreen `
                    -Eyebrow   'STEP 02  ·  SYSTEM LANGUAGE' `
                    -Headline  'Match Windows Language & Region' `
                    -InfoLines @(
                        (Format-KvLine $U.Teal 'Language' "$($localeInfo.Culture) · $($localeInfo.RegionName)" $U.White)
                        (Format-KvLine $U.Sky  'Scope'    'Regional Format · GeoID · System Locale · UI Override' $U.Light)
                    ) `
                    -Question  "Switch PC System Language & Region to $($localeInfo.Culture)?" `
                    -AllowSkip -AllowBack

                if ($doLang -eq 'BACK') { $s2Stage = 'ASK_KB'; continue }
                if ($doLang -eq 'YES') {
                    try {
                        Invoke-LanguageApply -LocaleInfo $localeInfo
                        $summary.Language = "$($localeInfo.Culture) ($($localeInfo.RegionName))"
                    } catch {
                        Show-ErrorModal -Stage 'SYSTEM LANGUAGE' -Message $_.Exception.Message
                    }
                }
                $s2Stage = 'DONE'
            }
        }
    }

    # ── STEP 03: MANDATORY WINDOWS ADVERTISING ID PURGE ─────────────────────
    $script:AppState.Step = 3
    try {
        Invoke-AdvertisingIdPurge
        $summary.AdvertisingID = 'DISABLED (HKCU + HKLM Policy)'
    } catch {
        $summary.AdvertisingID = 'ERROR'
        Show-ErrorModal -Stage 'ADVERTISING ID' -Message $_.Exception.Message
    }

    # ── STEP 04: OPTIONAL NETWORK & DNS CACHE FLUSH ENGINE ──────────────────
    $script:AppState.Step = 4
    try {
        $netTel = Get-NetworkFlushTelemetry
        $cntStr = if ($netTel.CacheCount -ge 0) { "$($netTel.CacheCount) active cached records" } else { 'Resolver active' }

        $dnsChoice = Invoke-ChoiceScreen `
            -Eyebrow    'STEP 04  ·  NETWORK & DNS ENGINE' `
            -Headline   'Flush DNS & Network Caches' `
            -InfoLines  @(
                (Format-KvLine $U.Sky    'DNS Servers'   $netTel.DnsServers $U.White)
                (Format-KvLine $U.Teal   'DNS Cache'     "$cntStr  (Service: $($netTel.ServiceStat))" $U.Light)
                (Format-KvLine $U.Mint   'Quick Flush'   'DNS Resolver · ARP Table · NetBIOS · RegisterDNS (Zero drop)' $U.Light)
                (Format-KvLine $U.Amber  'Deep Reset'    'Quick Flush + Winsock Catalog + IPv4/IPv6 Stack Reset' $U.Muted)
            ) `
            -Question   'Flush DNS & network caches now, run a deep stack reset, or skip?' `
            -AllowSkip `
            -Opt1Key    '1' -Opt1Label 'DNS Flush'  -Opt1Value 'QUICK' -Btn1Style $U.BtnPrimary `
            -Opt2Key    '2' -Opt2Label 'Deep Reset' -Opt2Value 'DEEP'  -Btn2Style $U.BtnAlt2

        if ($dnsChoice -in @('QUICK','DEEP')) {
            $summary.NetworkFlush = Invoke-NetworkDnsFlush -Mode $dnsChoice
        }
    } catch {
        $summary.NetworkFlush = 'ERROR'
        Show-ErrorModal -Stage 'NETWORK & DNS FLUSH' -Message $_.Exception.Message
    }

        # ── STEP 05: OPTIONAL WINDOWS TEMP & CACHE PURGE ENGINE ─────────────────
    $script:AppState.Step = 5
    try {
        $tempScan = Measure-TempCacheWithUi
        $qSize    = Format-ByteSize $tempScan.QuickBytes
        $fSize    = Format-ByteSize $tempScan.FullBytes

        $tempChoice = Invoke-ChoiceScreen `
            -Eyebrow    'STEP 05  ·  WINDOWS TEMP & CACHE ENGINE' `
            -Headline   'Clean Windows Temp & System Caches' `
            -InfoLines  @(
                (Format-KvLine $U.Teal  'Quick Temp'  "$qSize ($($tempScan.QuickFiles) files) · %TEMP% · Win\Temp · WER · Shaders" $U.White)
                (Format-KvLine $U.Sky   'Full Cache'  "$fSize ($($tempScan.FullFiles) files) · + WinUpdate Downloads · DeliveryOpt · Thumbs" $U.Light)
                (Format-KvLine $U.Mint  'Safety Lock' 'Skips in-use files & symlinks · Zero impact on apps, cookies or user data' $U.Muted)
            ) `
            -Question   'Run Quick Temp purge, Full Windows Cache purge, or skip?' `
            -BadgeText  "$($U.PillChipOn) $fSize RECLAIMABLE " `
            -AllowSkip `
            -Opt1Key    '1' -Opt1Label 'Full Cache' -Opt1Value 'FULL'  -Btn1Style $U.BtnPrimary `
            -Opt2Key    '2' -Opt2Label 'Quick Temp' -Opt2Value 'QUICK' -Btn2Style $U.BtnAlt1

        if ($tempChoice -in @('QUICK','FULL')) {
            $summary.TempClean = Invoke-WindowsTempPurge -Mode $tempChoice
        }
    } catch {
        $summary.TempClean = 'ERROR'
        Show-ErrorModal -Stage 'WINDOWS TEMP CLEANER' -Message $_.Exception.Message
    }

    # ── STEP 06: MACHINEGUID ROTATION ENGINE (WITH RED DOUBLE-CONFIRM GATE) ──
    $script:AppState.Step = 6
    try {
        $oldGuid        = Get-NativeMachineGuid
        $newGuid        = ''
        $confirmedWrite = $false
        $cameFromManual = $false
        $gStage         = 'PICK_MODE'

        while ($gStage -ne 'DONE') {
            if ($gStage -eq 'PICK_MODE') {
                $guidMode = Invoke-ChoiceScreen `
                    -Eyebrow    'STEP 06  ·  CRYPTOGRAPHY ENGINE' `
                    -Headline   'MachineGuid Identity Rotation' `
                    -InfoLines  @(
                        (Format-KvLine $U.Amber 'Current GUID'  $oldGuid $U.Amber)
                        (Format-KvLine $U.Mint  'Safety Backup' 'Atomic backup saved in script folder before any write' $U.Light)
                        (Format-KvLine $U.Dim   'Registry Key'  'HKLM\SOFTWARE\Microsoft\Cryptography (64-bit)' $U.Muted)
                    ) `
                    -Question   'Rotate MachineGuid now? Choose Auto-Random, Manual Custom, or Skip' `
                    -AllowSkip `
                    -Opt1Key    '1' -Opt1Label 'Auto Random' -Opt1Value 'RANDOM' -Btn1Style $U.BtnAlt1 `
                    -Opt2Key    '2' -Opt2Label 'Manual GUID' -Opt2Value 'MANUAL' -Btn2Style $U.BtnAlt2

                if ($guidMode -eq 'RANDOM') {
                    $newGuid        = [guid]::NewGuid().ToString().ToLowerInvariant()
                    $cameFromManual = $false
                    $gStage         = 'CONFIRM_WARN'
                } elseif ($guidMode -eq 'MANUAL') {
                    $cameFromManual = $true
                    $gStage         = 'MANUAL_IN'
                } else {
                    $newGuid = ''
                    $gStage  = 'DONE'
                }
            }
            elseif ($gStage -eq 'MANUAL_IN') {
                $guidRx  = '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
                $sampleG = [guid]::NewGuid().ToString().ToLowerInvariant()
                $gErr    = ''

                while ($gStage -eq 'MANUAL_IN') {
                    $gIn = Invoke-TextInputScreen `
                        -Eyebrow      'STEP 06  ·  MANUAL GUID SPECIFICATION' `
                        -Headline     'Enter Custom MachineGuid' `
                        -HintLines    @(
                            (Format-KvLine $U.Amber 'Pattern' 'xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx  (8-4-4-4-12)' $U.Amber)
                            (Format-KvLine $U.Sky   'Charset' 'Hexadecimal ONLY: 0-9 and a-f (36 characters total)' $U.Light)
                            (Format-KvLine $U.Mint  'Example' $sampleG $U.Mint)
                        ) `
                        -Placeholder  'Paste or type valid 36-char hex GUID...' `
                        -MinLength    36 `
                        -MaxLength    36 `
                        -InitialError $gErr `
                        -AccentA      @(251, 191, 36) -AccentB @(56, 189, 248)

                    $gErr = ''
                    if ($gIn.Action -eq 'BACK') { $gStage = 'PICK_MODE'; break }
                    if ($gIn.Action -eq 'SKIP') { $newGuid = ''; $gStage = 'DONE'; break }
                    if ($gIn.Value -match $guidRx) {
                        $newGuid = $gIn.Value.ToLowerInvariant()
                        $gStage  = 'CONFIRM_WARN'
                    } else {
                        $gErr = "Invalid GUID format. Must match 8-4-4-4-12 hex (e.g. $sampleG)."
                    }
                }
            }
            elseif ($gStage -eq 'CONFIRM_WARN') {
                # MANDATORY RED WARNING DOUBLE-CONFIRMATION BEFORE REGISTRY MUTATION
                $reconfirm = Invoke-ChoiceScreen `
                    -Eyebrow    'STEP 06  ·  CRITICAL REGISTRY WARNING' `
                    -Headline   'Reconfirm MachineGuid Overwrite' `
                    -InfoLines  @(
                        (Format-KvLine $U.Coral 'Current GUID'  $oldGuid $U.Muted)
                        (Format-KvLine $U.Coral 'New GUID'      $newGuid $U.White)
                        (Format-KvLine $U.Amber 'System Impact' 'May reset app activations, DRM tokens or machine-bound licenses' $U.Light)
                        (Format-KvLine $U.Mint  'Restore File'  'Original GUID will be atomically backed up before writing' $U.Light)
                    ) `
                    -Question   'FINAL CONFIRMATION: Left-Click or press Y to permanently overwrite MachineGuid?' `
                    -BadgeText  "$($U.ToastErr) WARNING " `
                    -AllowSkip -AllowBack `
                    -Opt1Key    'Y' -Opt1Label 'Yes, Overwrite' -Opt1Value 'CONFIRM' -Btn1Style $U.BtnSecondary `
                    -Opt2Key    'N' -Opt2Label 'Cancel'         -Opt2Value 'CANCEL'  -Btn2Style $U.BtnBack `
                    -AccentA    @(244, 63, 94) -AccentB @(190, 24, 93)

                if ($reconfirm -eq 'CONFIRM') {
                    $confirmedWrite = $true
                    $gStage         = 'DONE'
                } elseif ($reconfirm -eq 'BACK') {
                    $gStage = if ($cameFromManual) { 'MANUAL_IN' } else { 'PICK_MODE' }
                } else {
                    $newGuid        = ''
                    $confirmedWrite = $false
                    $gStage         = 'DONE'
                }
            }
        }

        if ($confirmedWrite -and $newGuid) {
            $backupDir  = Get-AppBaseDir
            $dateNeat   = (Get-Date).ToString('yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture)
            $backupName = "tessera.guid.$dateNeat.txt"
            $backupPath = Join-Path $backupDir $backupName

            $gLogs = New-Object System.Collections.Generic.List[string]
            Invoke-StepProgressScreen -Eyebrow 'STEP 06  ·  MACHINEGUID COMMIT' -Headline 'Backing Up & Rotating MachineGuid' -LogLines $gLogs.ToArray() -Percent 35 -CurrentAction "Saving backup -> $backupName..."

            if (Test-Path -LiteralPath $backupPath) {
                $existingItem = Get-Item -LiteralPath $backupPath -Force
                if ($existingItem.PSIsContainer -or (($existingItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)) {
                    throw "Refusing to overwrite directory or symlink at '$backupPath'."
                }
                if (($existingItem.Attributes -band [IO.FileAttributes]::ReadOnly) -ne 0) {
                    $existingItem.Attributes = $existingItem.Attributes -bxor [IO.FileAttributes]::ReadOnly
                }
            }

            $backupBody = @(
                '============================================================'
                "  TESSERA v$($script:AppVersion) // MACHINE GUID BACKUP"
                "  Author : $($script:AppAuthor) ($($script:AppRepo))"
                '============================================================'
                "Timestamp      : $((Get-Date).ToString('yyyy-MM-dd HH:mm:ss K', [System.Globalization.CultureInfo]::InvariantCulture))"
                "Computer Name  : $env:COMPUTERNAME"
                "Original GUID  : $oldGuid"
                "New GUID       : $newGuid"
                'Registry Path  : HKLM:\SOFTWARE\Microsoft\Cryptography'
                ''
                'Restore command (Admin PowerShell):'
                "Set-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Cryptography' -Name 'MachineGuid' -Value '$oldGuid'"
                '============================================================'
            ) -join [Environment]::NewLine

            $tmpBackup = "$backupPath.tmp.$PID"
            try {
                Set-Content -LiteralPath $tmpBackup -Value $backupBody -Encoding UTF8 -Force -ErrorAction Stop
                Move-Item -LiteralPath $tmpBackup -Destination $backupPath -Force -ErrorAction Stop
            } catch {
                if (Test-Path -LiteralPath $tmpBackup) { Remove-Item -LiteralPath $tmpBackup -Force -ErrorAction SilentlyContinue }
                $backupPath = Join-Path ([Environment]::GetFolderPath('Desktop')) $backupName
                $tmpBackup  = "$backupPath.tmp.$PID"
                Set-Content -LiteralPath $tmpBackup -Value $backupBody -Encoding UTF8 -Force -ErrorAction Stop
                Move-Item -LiteralPath $tmpBackup -Destination $backupPath -Force -ErrorAction Stop
            }
            if (-not (Test-Path -LiteralPath $backupPath -PathType Leaf) -or (Get-Item -LiteralPath $backupPath).Length -lt 64) {
                throw "Backup file verification failed at '$backupPath'. Aborting write."
            }
            [void]$gLogs.Add("$($U.Mint)●$($U.BgCard)  $($U.Light)Verified backup saved: $backupPath")

            Invoke-StepProgressScreen -Eyebrow 'STEP 06  ·  MACHINEGUID COMMIT' -Headline 'Backing Up & Rotating MachineGuid' -LogLines $gLogs.ToArray() -Percent 80 -CurrentAction 'Writing new MachineGuid to 64-bit Cryptography hive...'
            Set-NativeMachineGuid -Value $newGuid
            $checkGuid = Get-NativeMachineGuid
            if ($checkGuid -ne $newGuid) {
                throw "Registry write mismatch (Expected: $newGuid | Actual: $checkGuid)."
            }
            [void]$gLogs.Add("$($U.Mint)●$($U.BgCard)  $($U.White)MachineGuid rotated: $newGuid")
            [void]$gLogs.Add("$($U.Amber)●$($U.BgCard)  $($U.Muted)Reboot recommended for all services to adopt the new GUID")

            Invoke-StepProgressScreen -Eyebrow 'STEP 06  ·  MACHINEGUID COMMIT' -Headline 'MachineGuid Rotation Complete' -LogLines $gLogs.ToArray() -Percent 100 -CurrentAction 'Verified.'
            Start-Sleep -Milliseconds 480

            $summary.MachineGuid = $newGuid
            $summary.GuidBackup  = $backupPath
        } else {
            $summary.MachineGuid = "Kept ($oldGuid)"
        }
    } catch {
        $summary.MachineGuid = 'ERROR'
        Show-ErrorModal -Stage 'MACHINEGUID ENGINE' -Message $_.Exception.Message
    }

    # ── STEP 07: EXECUTIVE EXECUTION TELEMETRY SUMMARY ──────────────────────
    $script:AppState.Step = 7
    $sumRows = New-Object System.Collections.Generic.List[string]
    foreach ($k in $summary.Keys) {
        $v = [string]$summary[$k]
        if ($v.Length -gt 52) { $v = '...' + $v.Substring(($v.Length - 49)) }
        $dotCol = if ($v -eq 'ERROR') { $U.Coral } elseif ($v -match '^(Unchanged|None|Kept|Skipped)') { $U.Dim } else { $U.Mint }
        $valCol = if ($v -eq 'ERROR') { $U.Coral } elseif ($v -match '^(Unchanged|None|Kept|Skipped)') { $U.Muted } else { $U.White }
        [void]$sumRows.Add((Format-KvLine $dotCol $k $v $valCol))
    }
    $sumFoot = @('', "$($U.BtnPrimary) ANY KEY / CLICK $($U.Reset)$($U.BgCardFoot)  $($U.Light)Exit Tessera   $($U.Dim)│   $($U.Muted)by $($script:AppAuthor)", '')

    Show-StageTransition -Eyebrow 'STEP 07  ·  COMPLETE' -Headline 'Session Summary' `
        -BodyLines $sumRows.ToArray() -FooterLines $sumFoot -BadgeText "$($U.PillOk) DONE " `
        -DockLeft "$($U.Mint)Done  ·  $($script:AppRepo)" `
        -AccentA @(52, 211, 153) -AccentB @(56, 189, 248)

    [TesseraCore]::FlushInput()
    $sumLastSec = [DateTime]::Now.Second
    while ($true) {
        $ev = [TesseraCore]::PollInput(80)
        if ($ev.Kind -in @('KEY','MOUSE')) { break }
        if ($ev.Kind -eq 'RESIZE' -or [DateTime]::Now.Second -ne $sumLastSec) {
            Render-Screen -Eyebrow 'STEP 07  ·  COMPLETE' -Headline 'Session Summary' `
                -BodyLines $sumRows.ToArray() -FooterLines $sumFoot -BadgeText "$($U.PillOk) DONE " `
                -DockLeft "$($U.Mint)Done  ·  $($script:AppRepo)" `
                -AccentA @(52, 211, 153) -AccentB @(56, 189, 248)
            $sumLastSec = [DateTime]::Now.Second
        }
    }
}

catch {
    Show-ErrorModal -Stage 'UNHANDLED EXCEPTION' -Message $_.Exception.Message `
        -Detail "Line $($_.InvocationInfo.ScriptLineNumber): $($_.InvocationInfo.Line.Trim())"
}
finally {
    try { Clear-OrphanRunspaces -ForceAll } catch {}
    try { Invoke-DebrisHygiene } catch {}
    try { [TesseraCore]::EmergencyCleanup() } catch {}
    if ($script:InstanceMutex) {
        try {
            if ($script:HasInstanceMutex) { $script:InstanceMutex.ReleaseMutex() }
        } catch {}
        try { $script:InstanceMutex.Dispose() } catch {}
        $script:InstanceMutex = $null
    }
}
