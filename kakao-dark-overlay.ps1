param(
    [int]$MinWindowSize = 120,
    [switch]$DisableClipping,
    [switch]$DebugClipping
)

# ---- DPI Awareness (스레드 단위 강제 + 폴백 체인) ----
Add-Type @"
using System;
using System.Runtime.InteropServices;
public class DpiHelper {
    [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr value);
    [DllImport("user32.dll")] public static extern IntPtr SetThreadDpiAwarenessContext(IntPtr dpiContext);
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
}
"@
try {
    $procOk = [DpiHelper]::SetProcessDpiAwarenessContext([IntPtr]::new(-4))
    if (-not $procOk) { [DpiHelper]::SetProcessDPIAware() | Out-Null }
    [DpiHelper]::SetThreadDpiAwarenessContext([IntPtr]::new(-4)) | Out-Null
} catch {
    try { [DpiHelper]::SetProcessDPIAware() | Out-Null } catch { }
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::SetUnhandledExceptionMode([System.Windows.Forms.UnhandledExceptionMode]::CatchException)
[System.Windows.Forms.Application]::EnableVisualStyles()

# ---- 설정/로그 파일 ----
$configDir  = Join-Path $env:APPDATA "KakaoDarkOverlay"
$configFile = Join-Path $configDir "settings.txt"
$debugLog   = Join-Path $configDir "debug.log"
if (-not (Test-Path $configDir)) { New-Item -ItemType Directory -Path $configDir | Out-Null }

function Write-DebugLog($text) {
    try {
        # 창을 드래그하는 동안 클리핑 로그가 많이 쌓이므로 1MB를 넘으면 비운다.
        if ((Test-Path $debugLog) -and (Get-Item $debugLog).Length -gt 1MB) { Clear-Content $debugLog }
        Add-Content -Path $debugLog -Encoding UTF8 -Value ("[{0}] {1}" -f (Get-Date -Format "u"), $text)
    } catch { }
}

[System.Windows.Forms.Application]::add_ThreadException({
    param($sender, $e)
    Write-DebugLog ("THREAD EXCEPTION: " + $e.Exception.ToString())
})
[System.AppDomain]::CurrentDomain.add_UnhandledException({
    param($sender, $e)
    Write-DebugLog ("UNHANDLED EXCEPTION: " + $e.ExceptionObject.ToString())
})

# 기본값 + 저장된 설정 불러오기
$script:currentPercent = 40
$script:currentPollMs  = 16
if (Test-Path $configFile) {
    foreach ($line in (Get-Content $configFile -ErrorAction SilentlyContinue)) {
        if ($line -match '^OpacityPercent=(\d+)$') {
            $v = [int]$Matches[1]
            if ($v -ge 0 -and $v -le 90) { $script:currentPercent = $v }
        } elseif ($line -match '^PollIntervalMs=(\d+)$') {
            $v = [int]$Matches[1]
            if ($v -ge 8 -and $v -le 500) { $script:currentPollMs = $v }
        }
    }
}

function Save-Settings {
    Set-Content -Path $configFile -Value @(
        "OpacityPercent=$($script:currentPercent)"
        "PollIntervalMs=$($script:currentPollMs)"
    )
}

# ---- 버전 / 업데이트 ----
# 새 버전을 릴리스할 때는 이 값과 깃허브 릴리스 태그(vX.Y.Z)를 같이 올린다.
$script:AppVersion = "3.0.4"
$script:AppDir     = $PSScriptRoot
$script:RepoApi    = "https://api.github.com/repos/YooTaeJeong/Kakaotalk-Dimmer"
$script:RepoRaw    = "https://raw.githubusercontent.com/YooTaeJeong/Kakaotalk-Dimmer"
$script:UpdateFiles = @("kakao-dark-overlay.ps1", "run-kakao-dark-overlay.vbs", "icon.ico")

# "v3.0.2", "New Version (v3.0.2)" 같은 문자열에서 버전 숫자만 뽑는다.
function Get-VersionObj($text) {
    $m = [regex]::Match([string]$text, '\d+(\.\d+){1,3}')
    if ($m.Success) { return [version]$m.Value }
    return $null
}

function Show-UpdateMessage($text, $buttons = "OK", $icon = "Information") {
    return [System.Windows.Forms.MessageBox]::Show($text, "최신 버전 확인",
        [System.Windows.Forms.MessageBoxButtons]$buttons, [System.Windows.Forms.MessageBoxIcon]$icon)
}

function Enable-Tls12 {
    # Windows PowerShell 5.1은 기본값이 옛날 TLS라 깃허브 접속이 실패할 수 있다.
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
}

# 깃허브의 최신 릴리스 정보 (실패하면 $null)
function Get-LatestRelease {
    try {
        Enable-Tls12
        return Invoke-RestMethod -Uri "$($script:RepoApi)/releases/latest" -UseBasicParsing -TimeoutSec 10 `
            -Headers @{ "User-Agent" = "Kakaotalk-Dimmer"; "Accept" = "application/vnd.github+json" }
    } catch {
        Write-DebugLog ("UPDATE CHECK ERROR: " + $_.Exception.Message)
        return $null
    }
}

# 해당 릴리스(태그)의 파일을 받아 이 폴더의 파일과 바꾼다. 성공하면 $true.
# 기존 파일은 %APPDATA%\KakaoDarkOverlay\backup\v<현재버전>에 남겨 둔다.
function Install-Update($tag) {
    $tmp = Join-Path $env:TEMP ("KakaoDimmerUpdate_" + [guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path $tmp | Out-Null
    try {
        Enable-Tls12
        foreach ($f in $script:UpdateFiles) {
            Invoke-WebRequest -Uri "$($script:RepoRaw)/$tag/$f" -OutFile (Join-Path $tmp $f) -UseBasicParsing -TimeoutSec 30 `
                -Headers @{ "User-Agent" = "Kakaotalk-Dimmer" }
        }
        # 받은 스크립트가 온전한지 확인한다 (중간에 끊겼거나 문법 오류가 있으면 기존 파일을 건드리지 않음)
        $newScript = Join-Path $tmp "kakao-dark-overlay.ps1"
        $parseErrors = $null
        [System.Management.Automation.Language.Parser]::ParseFile($newScript, [ref]$null, [ref]$parseErrors) | Out-Null
        if ($parseErrors.Count -gt 0) { throw "받은 스크립트에 문법 오류가 있습니다." }
        if (-not (Select-String -Path $newScript -Pattern 'AppVersion' -Quiet)) { throw "받은 스크립트가 올바르지 않습니다." }

        $backup = Join-Path $configDir ("backup\v" + $script:AppVersion)
        New-Item -ItemType Directory -Path $backup -Force | Out-Null
        foreach ($f in $script:UpdateFiles) {
            $cur = Join-Path $script:AppDir $f
            if (Test-Path $cur) { Copy-Item $cur $backup -Force }
        }
        foreach ($f in $script:UpdateFiles) {
            Copy-Item (Join-Path $tmp $f) (Join-Path $script:AppDir $f) -Force
        }
        Write-DebugLog ("updated v{0} -> {1} (backup: {2})" -f $script:AppVersion, $tag, $backup)
        return $true
    } catch {
        Write-DebugLog ("UPDATE INSTALL ERROR: " + $_.Exception.ToString())
        Show-UpdateMessage ("업데이트하지 못했습니다. 지금 버전을 그대로 사용합니다.`n`n" + $_.Exception.Message) "OK" "Warning" | Out-Null
        return $false
    } finally {
        Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# 트레이 "최신 버전 확인"
function Invoke-UpdateCheck {
    $rel = Get-LatestRelease
    if (-not $rel) {
        Show-UpdateMessage "깃허브에서 버전 정보를 가져오지 못했습니다.`n인터넷 연결을 확인한 뒤 다시 눌러 주세요." "OK" "Warning" | Out-Null
        return
    }
    $latest  = Get-VersionObj $rel.tag_name
    $current = Get-VersionObj $script:AppVersion
    if (-not $latest) {
        Show-UpdateMessage ("깃허브 최신 릴리스의 버전을 알 수 없습니다. ({0})" -f $rel.tag_name) "OK" "Warning" | Out-Null
        return
    }
    if ($latest -le $current) {
        Show-UpdateMessage ("최신 버전을 사용 중입니다. (v{0})" -f $script:AppVersion) | Out-Null
        return
    }

    # 메시지 창에서 보기 좋게 마크다운 기호(## 제목, `코드`)는 뺀다
    $notes = (([string]$rel.body) -replace '(?m)^#+\s*', '' -replace '`', '').Trim()
    if ($notes.Length -gt 700) { $notes = $notes.Substring(0, 700) + " ..." }
    $answer = Show-UpdateMessage ("구버전을 사용중입니다. 최신버전으로 업데이트 해주세요.`n`n지금 버전: v{0}`n최신 버전: {1}`n`n{2}`n`n지금 내려받아 업데이트할까요? 끝나면 프로그램이 자동으로 다시 시작됩니다." -f $script:AppVersion, $rel.tag_name, $notes) "YesNo" "Question"
    if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) { return }

    if (Install-Update $rel.tag_name) {
        # 지금 프로그램을 끄고(카톡 창 원래대로) 2초 뒤 새 버전을 실행한다.
        $vbs = Join-Path $script:AppDir "run-kakao-dark-overlay.vbs"
        Start-Process -FilePath "cmd.exe" -WindowStyle Hidden `
            -ArgumentList ('/c ping -n 3 127.0.0.1 >nul & start "" wscript.exe "' + $vbs + '"')
        Stop-Overlay
    }
}

# ---- 오버레이 전용 Form 클래스 ----
Add-Type -ReferencedAssemblies "System.Windows.Forms","System.Drawing" -TypeDefinition @"
using System;
using System.Windows.Forms;

public class OverlayForm : Form {
    private const int WM_NCHITTEST = 0x0084;
    private const int HTTRANSPARENT = -1;

    public OverlayForm() {
        FormBorderStyle = FormBorderStyle.None;
        ShowInTaskbar = false;
        StartPosition = FormStartPosition.Manual;
        BackColor = System.Drawing.Color.Black;
        TopMost = true;
    }

    protected override CreateParams CreateParams {
        get {
            var cp = base.CreateParams;
            cp.ExStyle |= 0x00000020; // WS_EX_TRANSPARENT (클릭 통과)
            cp.ExStyle |= 0x00080000; // WS_EX_LAYERED (반투명)
            cp.ExStyle |= 0x00000080; // WS_EX_TOOLWINDOW
            cp.ExStyle |= 0x08000000; // WS_EX_NOACTIVATE
            return cp;
        }
    }

    // .NET이 내부적으로 Show() 시 SW_SHOWNOACTIVATE를 쓰도록 함 (별도 API 호출 불필요)
    protected override bool ShowWithoutActivation {
        get { return true; }
    }

    protected override void WndProc(ref Message m) {
        if (m.Msg == WM_NCHITTEST) { m.Result = (IntPtr)HTTRANSPARENT; return; }
        // 배율(DPI)이 다른 모니터로 넘어갈 때 WinForms가 창 크기/위치를 멋대로 바꾸지 않게 무시.
        // 위치는 타이머에서 SetWindowPos로 물리 픽셀 기준으로 직접 맞춘다.
        if (m.Msg == 0x02E0 /* WM_DPICHANGED */) { m.Result = IntPtr.Zero; return; }
        base.WndProc(ref m);
    }
}
"@

# ---- Win32 API ----
Add-Type @"
using System;
using System.Runtime.InteropServices;
using System.Text;
using System.Collections.Generic;

public class Win32 {
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumWindowsProc enumProc, IntPtr lParam);
    [DllImport("user32.dll")] public static extern int GetWindowThreadProcessId(IntPtr hWnd, out int lpdwProcessId);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hWnd);
    [DllImport("user32.dll", CharSet = CharSet.Auto)] public static extern int GetClassName(IntPtr hWnd, StringBuilder lpClassName, int nMaxCount);
    [DllImport("user32.dll", CharSet = CharSet.Auto)] public static extern int GetWindowText(IntPtr hWnd, StringBuilder lpString, int nMaxCount);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);
    [DllImport("user32.dll")] public static extern int GetWindowLong(IntPtr hWnd, int nIndex);
    [DllImport("dwmapi.dll")] public static extern int DwmGetWindowAttribute(IntPtr hWnd, int dwAttribute, out int pvAttribute, int cbAttribute);
    [DllImport("user32.dll")] public static extern bool EnumChildWindows(IntPtr hWndParent, EnumWindowsProc enumProc, IntPtr lParam);
    [DllImport("user32.dll")] public static extern IntPtr GetParent(IntPtr hWnd);

    public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    // 카톡 창 안의 자식 창(목록, 광고 배너 등) 구조를 한 줄씩 문자열로 만든다.
    // 좌표는 부모 창 기준 상대값이라 창을 드래그해도 결과가 바뀌지 않는다 (로그 중복 방지).
    public static string DumpChildren(IntPtr parent) {
        RECT pr;
        GetWindowRect(parent, out pr);
        var sb = new StringBuilder();
        EnumChildWindows(parent, (h, l) => {
            RECT r;
            GetWindowRect(h, out r);
            sb.AppendFormat("    hwnd={0} parent={1} class={2} title='{3}' visible={4} rel=L{5},T{6},W{7},H{8}\r\n",
                h, GetParent(h), GetClassNameOf(h), GetTitleOf(h), IsWindowVisible(h),
                r.Left - pr.Left, r.Top - pr.Top, r.Right - r.Left, r.Bottom - r.Top);
            return true;
        }, IntPtr.Zero);
        return sb.ToString();
    }

    // 백그라운드로 내려간 UWP 앱(설정, 계산기, 스토어 등)은 IsWindowVisible=true지만 실제로는
    // DWM이 숨겨둔(cloaked) 창이다. 이런 창이 특정 모니터에 걸쳐 있으면 카톡을 가린 것으로
    // 오인해서 그 모니터의 오버레이가 통째로 잘려나갔다.
    public static bool IsCloaked(IntPtr hWnd) {
        int cloaked = 0;
        try {
            if (DwmGetWindowAttribute(hWnd, 14 /* DWMWA_CLOAKED */, out cloaked, sizeof(int)) != 0) return false;
        } catch { return false; }
        return cloaked != 0;
    }

    public static string GetTitleOf(IntPtr hWnd) {
        var sb = new StringBuilder(256);
        GetWindowText(hWnd, sb, 256);
        return sb.ToString();
    }
    public struct RECT { public int Left, Top, Right, Bottom; }

    private static readonly HashSet<string> ShellClassNames = new HashSet<string> {
        "Progman", "WorkerW", "Shell_TrayWnd", "Shell_SecondaryTrayWnd"
    };

    // 툴팁/메뉴/드롭다운처럼 "진짜 보이는 창"이 아니라 OS가 잠깐 띄우는 보조용 창들.
    // 이런 것까지 오버레이 대상에 넣으면 화면 아무 데나 까만 사각형이 깜빡이는 부작용이 생긴다.
    private static readonly HashSet<string> HelperClassNames = new HashSet<string> {
        "tooltips_class32", "#32768", "ComboLBox", "DropDown"
    };

    public static string GetClassNameOf(IntPtr hWnd) {
        var sb = new StringBuilder(256);
        GetClassName(hWnd, sb, 256);
        return sb.ToString();
    }

    public static bool IsShellWindow(IntPtr hWnd) {
        string cls = GetClassNameOf(hWnd);
        if (ShellClassNames.Contains(cls)) return true;
        // HwndWrapper[...]: WPF 기반 백그라운드 유틸리티들이 자신도 모르게 끼어드는 경우가 있어 제외
        if (cls.StartsWith("HwndWrapper[")) return true;
        // 펜/필기 입력용 투명 창. 주 모니터 전체를 덮고 있어서 그 모니터의 오버레이가 통째로 잘렸다.
        if (cls.StartsWith("ShellHandwritingCanvas")) return true;
        // 클릭이 통과하는(WS_EX_TRANSPARENT) 창은 화면을 실제로 가리지 않는 오버레이류이므로 제외
        if ((GetWindowLong(hWnd, -20 /* GWL_EXSTYLE */) & 0x20 /* WS_EX_TRANSPARENT */) != 0) return true;
        return false;
    }

    public static bool IsHelperWindow(IntPtr hWnd) {
        return HelperClassNames.Contains(GetClassNameOf(hWnd));
    }

    public static List<IntPtr> GetAllVisibleWindowsZOrder() {
        var result = new List<IntPtr>();
        EnumWindows((hWnd, lParam) => {
            // 제목(title)이 비어있어도 대상에 포함시킨다 - 카카오톡 내장 이미지/파일 뷰어처럼
            // 제목 없는 팝업도 어둡게 하려면 필요하다. 대신 진짜 보조용 창(툴팁/메뉴 등)은
            // IsHelperWindow로 따로 걸러낸다.
            if (IsWindowVisible(hWnd) && !IsIconic(hWnd) && !IsShellWindow(hWnd) && !IsHelperWindow(hWnd) && !IsCloaked(hWnd)) {
                result.Add(hWnd);
            }
            return true;
        }, IntPtr.Zero);
        return result;
    }
}
"@

Add-Type @"
using System;
using System.Runtime.InteropServices;

public class Win32Extra {
    [DllImport("user32.dll")]
    public static extern bool SetLayeredWindowAttributes(IntPtr hwnd, uint crKey, byte bAlpha, uint dwFlags);
    [DllImport("user32.dll")]
    public static extern bool SetWindowDisplayAffinity(IntPtr hWnd, uint dwAffinity);
    [DllImport("user32.dll")]
    public static extern int SetWindowRgn(IntPtr hWnd, IntPtr hRgn, bool bRedraw);
    [DllImport("user32.dll")]
    public static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int X, int Y, int cx, int cy, uint uFlags);
    [DllImport("gdi32.dll")]
    public static extern IntPtr CreateRectRgn(int x1, int y1, int x2, int y2);
    [DllImport("gdi32.dll")]
    public static extern int CombineRgn(IntPtr hrgnDest, IntPtr hrgnSrc1, IntPtr hrgnSrc2, int fnCombineMode);
    [DllImport("gdi32.dll")]
    public static extern bool DeleteObject(IntPtr hObject);
    [DllImport("user32.dll")]
    public static extern bool DestroyIcon(IntPtr hIcon);
}
"@

# ---- 카톡 메인 창 하단 광고 숨기기 ----
# 메인 창(제목 '카카오톡') 구조:
#   - OnlineMainView_...      : 친구/채팅 목록 영역 (광고 칸 바로 위에서 끝남)
#   - 제목 없는 EVA_ChildWindow : 맨 아래 100px 광고 자리
#   - 광고 내용은 광고 자리와 똑같은 위치에 겹쳐 뜨는 별도 최상위 창(제목 없는 EVA_Window_Dblclk)이 그린다
# 광고 자리와 광고 창을 숨기고, 목록 영역을 광고 자리 끝까지 늘려서 빈칸이 안 남게 한다.
# 카톡이 광고를 다시 띄우거나 레이아웃을 되돌려도 매 틱마다 다시 맞춘다.
Add-Type @"
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public static class KakaoAd {
    public delegate bool EnumProc(IntPtr hWnd, IntPtr lParam);
    public struct RECT { public int Left, Top, Right, Bottom; }

    [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc proc, IntPtr lParam);
    [DllImport("user32.dll", CharSet = CharSet.Auto)] static extern IntPtr FindWindowEx(IntPtr parent, IntPtr after, string cls, string title);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr hWnd, out RECT r);
    [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr hWnd, IntPtr after, int X, int Y, int cx, int cy, uint flags);
    [DllImport("user32.dll", CharSet = CharSet.Auto)] static extern int GetWindowText(IntPtr hWnd, StringBuilder sb, int n);
    [DllImport("user32.dll", CharSet = CharSet.Auto)] static extern int GetClassName(IntPtr hWnd, StringBuilder sb, int n);

    const int SW_HIDE = 0;
    const uint SWP_NOMOVE = 0x0002, SWP_NOZORDER = 0x0004, SWP_NOACTIVATE = 0x0010;

    static string TextOf(IntPtr h) { var sb = new StringBuilder(256); GetWindowText(h, sb, 256); return sb.ToString(); }
    static string ClassOf(IntPtr h) { var sb = new StringBuilder(256); GetClassName(h, sb, 256); return sb.ToString(); }

    // ---- 새 Qt 버전(KakaoTalkUI.exe) ----
    // 메인 창(제목 '카카오톡') 안에는 자식 창이 없고, 광고는 메인 창 하단에 겹쳐 뜨는 제목 'KakaoTalkUI'
    // 별도 창(약 400x100)이 그린다. 광고 창을 숨기면 카톡이 비워 둔 회색 띠가 남는다. 카톡 화면은 Qt가 직접
    // 그려서 안쪽 목록만 늘릴 방법이 없으므로:
    //   1) 메인 창을 그 띠 높이(cut)만큼 아래로 늘리고
    //   2) SetWindowRgn으로 늘어난 아래쪽 띠를 잘라내서
    // 보이는 창 크기는 그대로, 목록은 원래 창 바닥까지 보이게 한다.
    [DllImport("user32.dll")] static extern bool IsWindow(IntPtr hWnd);
    [DllImport("user32.dll")] static extern bool IsIconic(IntPtr hWnd);
    [DllImport("user32.dll")] static extern bool IsZoomed(IntPtr hWnd);
    [DllImport("user32.dll")] static extern int SetWindowRgn(IntPtr hWnd, IntPtr hRgn, bool bRedraw);
    [DllImport("gdi32.dll")] static extern IntPtr CreateRectRgn(int x1, int y1, int x2, int y2);
    [DllImport("user32.dll")] static extern IntPtr MonitorFromWindow(IntPtr hWnd, uint flags);
    [DllImport("user32.dll")] static extern bool GetMonitorInfo(IntPtr hMonitor, ref MONITORINFO info);
    [DllImport("dwmapi.dll")] static extern int DwmGetWindowAttribute(IntPtr hWnd, int attr, out RECT value, int size);
    [StructLayout(LayoutKind.Sequential)]
    public struct MONITORINFO { public int cbSize; public RECT rcMonitor; public RECT rcWork; public uint dwFlags; }
    const int SW_SHOWNA = 8;
    // 창 크기를 바꿀 때 WM_WINDOWPOSCHANGING을 보내지 않는다. 이걸 보내면 윈도우가 창 최대 크기(대략 화면 높이)로
    // 잘라 버려서, 화면 높이에 가까운 창이나 최대화된 창은 필요한 만큼 늘어나지 않았다.
    const uint SWP_NOSENDCHANGING = 0x0400;

    static readonly Dictionary<IntPtr, IntPtr> qtAdToMain = new Dictionary<IntPtr, IntPtr>();  // 광고 창 -> 메인 창
    static readonly Dictionary<IntPtr, int> qtAdCutH = new Dictionary<IntPtr, int>();          // 광고 창 -> 잘라낼 높이(px)
    static readonly Dictionary<IntPtr, int> qtCut = new Dictionary<IntPtr, int>();             // 메인 창 -> 잘라낸 아래쪽 높이(px)
    static readonly Dictionary<IntPtr, string> qtCutSig = new Dictionary<IntPtr, string>();    // 메인 창 -> 마지막으로 적용한 잘라내기 영역
    static readonly Dictionary<IntPtr, RECT> qtLastRect = new Dictionary<IntPtr, RECT>();      // 메인 창 -> 마지막으로 확인한 위치/크기 (있으면 = 늘려 둔 상태)
    static readonly Dictionary<IntPtr, DateTime> qtLastGrowAt = new Dictionary<IntPtr, DateTime>();
    static readonly Dictionary<IntPtr, int> qtGrowBurst = new Dictionary<IntPtr, int>();       // 짧은 간격으로 연달아 크기를 바꾼 횟수
    static readonly Dictionary<IntPtr, DateTime> qtChangedAt = new Dictionary<IntPtr, DateTime>(); // 메인 창 위치/크기가 마지막으로 바뀐 시각
    static readonly HashSet<IntPtr> qtSettled = new HashSet<IntPtr>();                         // 바뀐 뒤 "작업표시줄에 붙이기" 확인을 마친 창
    [DllImport("user32.dll")] static extern short GetAsyncKeyState(int vKey);

    // 오버레이도 잘라낸 만큼 줄여야 바탕화면 쪽을 어둡게 칠하지 않는다.
    public static int CutOf(IntPtr main) { int v; return qtCut.TryGetValue(main, out v) ? v : 0; }

    // 창이 있는 모니터의 작업 영역(작업표시줄 제외)
    static RECT WorkRectOf(IntPtr hWnd) {
        var mi = new MONITORINFO();
        mi.cbSize = Marshal.SizeOf(typeof(MONITORINFO));
        if (!GetMonitorInfo(MonitorFromWindow(hWnd, 2 /* MONITOR_DEFAULTTONEAREST */), ref mi)) {
            var none = new RECT(); none.Bottom = int.MaxValue; return none;
        }
        return mi.rcWork;
    }
    static int WorkBottomOf(IntPtr hWnd) { return WorkRectOf(hWnd).Bottom; }

    static bool SameRect(RECT a, RECT b) { return a.Left == b.Left && a.Top == b.Top && a.Right == b.Right && a.Bottom == b.Bottom; }

    // ---- 최대화 대신 "화면을 꽉 채운 일반 창" ----
    // 최대화된 새 카톡 창은 크기 변경을 즉시 거부한다(SetWindowPos 직후에도 원래 크기). 그래서 최대화되면 최대화를
    // 풀고 작업 영역을 꽉 채우는 일반 창으로 바꾼 뒤 늘린다. 이 상태에서 다시 최대화(버튼/제목 줄 더블클릭)하면
    // 최대화 전 크기로 돌아간다. 프로그램 종료 시에는 진짜 최대화로 되돌린다.
    public struct POINT { public int X, Y; }
    [StructLayout(LayoutKind.Sequential)]
    public struct WINDOWPLACEMENT { public int length, flags, showCmd; public POINT ptMinPosition, ptMaxPosition; public RECT rcNormalPosition; }
    [DllImport("user32.dll")] static extern bool GetWindowPlacement(IntPtr hWnd, ref WINDOWPLACEMENT wp);
    [DllImport("user32.dll")] static extern bool SetWindowPlacement(IntPtr hWnd, ref WINDOWPLACEMENT wp);
    const int SW_SHOWNOACTIVATE = 4, SW_SHOWMAXIMIZED = 3;

    class FakeMax {
        public RECT Saved;              // 최대화 전 일반 크기
        public bool SavedIncludesCut;   // Saved가 이미 광고 띠만큼 늘려 둔 크기인지
        public RECT Fake;               // 꽉 채운 일반 창의 위치/크기
    }
    static readonly Dictionary<IntPtr, FakeMax> qtFakeMax = new Dictionary<IntPtr, FakeMax>();

    static void PlaceNormal(IntPtr main, RECT r) {
        var wp = new WINDOWPLACEMENT();
        wp.length = Marshal.SizeOf(typeof(WINDOWPLACEMENT));
        GetWindowPlacement(main, ref wp);
        wp.flags = 0;
        wp.showCmd = SW_SHOWNOACTIVATE;
        wp.rcNormalPosition = r;
        SetWindowPlacement(main, ref wp);
        // 윈도우가 창 최대 크기로 잘랐을 수 있으니 정확한 크기로 한 번 더
        SetWindowPos(main, IntPtr.Zero, r.Left, r.Top, r.Right - r.Left, r.Bottom - r.Top, SWP_NOZORDER | SWP_NOACTIVATE | SWP_NOSENDCHANGING);
    }

    static void OnMaximized(IntPtr main, int cut, StringBuilder log) {
        RECT m;
        FakeMax fm;
        if (qtFakeMax.TryGetValue(main, out fm)) {
            // 꽉 채운 상태에서 다시 최대화 = 최대화 해제 버튼을 누른 것으로 보고 원래 크기로
            qtFakeMax.Remove(main);
            PlaceNormal(main, fm.Saved);
            GetWindowRect(main, out m);
            if (fm.SavedIncludesCut) { qtLastRect[main] = m; qtChangedAt[main] = DateTime.Now; qtSettled.Remove(main); }
            else qtLastRect.Remove(main);   // 늘린 적 없는 크기 -> 다음 틱에 처음 본 창처럼 늘린다
            log.Append("un-maximize to " + RectStr(m) + "; ");
            return;
        }

        var wp = new WINDOWPLACEMENT();
        wp.length = Marshal.SizeOf(typeof(WINDOWPLACEMENT));
        GetWindowPlacement(main, ref wp);
        GetWindowRect(main, out m);
        RECT work = WorkRectOf(main);
        int[] ins = SideInsetsOf(main, m);   // 좌우 투명 테두리는 화면 밖으로
        RECT fake;
        fake.Left = work.Left - ins[0];
        fake.Right = work.Right + ins[1];
        fake.Top = work.Top;
        fake.Bottom = work.Bottom + cut;

        fm = new FakeMax();
        RECT before;
        if (qtLastRect.TryGetValue(main, out before) && !SameRect(before, m)) {
            // 최대화 직전에 직접 확인해 둔 크기(이미 늘려 둔 크기). 윈도우가 기억하는 일반 크기(rcNormalPosition)는
            // 화면 가장자리에 붙였다 뗀 창이면 그 전 크기로 남아 있어서 믿을 수 없다.
            fm.Saved = before;
            fm.SavedIncludesCut = true;
        } else {
            // 처음부터 최대화된 채로 본 창: 윈도우가 기억하는 일반 크기 (늘리기 전)
            fm.Saved = wp.rcNormalPosition;
            fm.SavedIncludesCut = false;
        }
        PlaceNormal(main, fake);
        GetWindowRect(main, out m);
        fm.Fake = m;
        qtFakeMax[main] = fm;
        qtLastRect[main] = m;
        qtSettled.Add(main);
        log.Append("maximize -> fill work area " + RectStr(m) + " (saved " + RectStr(fm.Saved) + (fm.SavedIncludesCut ? ", grown" : "") + "); ");
    }

    // 창 좌우의 크기 조절용 투명 테두리(보통 8px). 잘라내기 영역에 이 테두리를 포함하면 DWM 대신
    // 옛날식 굵은 테두리가 그려질 수 있어서, 실제로 보이는 폭만 남긴다.
    static int[] SideInsetsOf(IntPtr hWnd, RECT wr) {
        RECT f;
        if (DwmGetWindowAttribute(hWnd, 9 /* DWMWA_EXTENDED_FRAME_BOUNDS */, out f, Marshal.SizeOf(typeof(RECT))) == 0)
            return new int[] { Math.Max(0, f.Left - wr.Left), Math.Max(0, wr.Right - f.Right) };
        return new int[] { 0, 0 };
    }

    static string RectStr(RECT r) { return "L" + r.Left + ",T" + r.Top + ",R" + r.Right + ",B" + r.Bottom; }

    // 화면 배율(100%=1.0, 150%=1.5). px 기준값은 100% 기준이라 다른 PC의 배율에 맞춰 키워 쓴다.
    [DllImport("user32.dll")] static extern uint GetDpiForWindow(IntPtr hWnd);
    static double ScaleOf(IntPtr hWnd) {
        try { uint dpi = GetDpiForWindow(hWnd); return dpi >= 96 ? dpi / 96.0 : 1.0; } catch { return 1.0; }
    }
    static int Px(IntPtr hWnd, int px100) { return (int)Math.Round(px100 * ScaleOf(hWnd)); }

    // 메인 창 제목: 한국어 카톡은 '카카오톡', 영어로 설정한 카톡은 'KakaoTalk'
    static bool IsMainTitle(string t) { return t == "카카오톡" || t == "KakaoTalk"; }

    // 광고 창 판별: 메인 창 안, 바닥에 붙어 있고, 배너 모양(100% 배율 기준 높이 80~150, 폭 300 이상).
    // 같은 'KakaoTalkUI' 제목의 툴팁/메뉴 같은 작은 창은 크기에서 걸러진다.
    static bool IsBannerOf(RECT r, RECT m, double s) {
        bool inside = r.Left >= m.Left && r.Right <= m.Right && r.Top >= m.Top && r.Bottom <= m.Bottom;
        bool atBottom = m.Bottom - r.Bottom <= 20 * s;
        int h = r.Bottom - r.Top, w = r.Right - r.Left;
        return inside && atBottom && h >= 80 * s && h <= 150 * s && w >= 300 * s;
    }

    // 보이는 바닥이 visibleBottom이 되도록 메인 창 높이를 바꾼다 (잘라낼 띠 cut만큼 더 길게).
    static void SetVisibleBottom(IntPtr main, RECT m, int visibleBottom, int cut, StringBuilder log, string why) {
        int curH = m.Bottom - m.Top;
        int newH = visibleBottom + cut - m.Top;
        if (newH <= cut || newH == curH) return;

        // 카톡이 크기 변경을 계속 되돌리면 서로 싸우며 깜빡이지 않도록, 1초 안에 5번 넘게 바꾸게 되면 멈춘다.
        DateTime now = DateTime.Now, lastAt;
        int burst = 0;
        if (qtLastGrowAt.TryGetValue(main, out lastAt) && (now - lastAt).TotalMilliseconds < 1000) qtGrowBurst.TryGetValue(main, out burst);
        if (burst >= 5) return;
        qtGrowBurst[main] = burst + 1;
        qtLastGrowAt[main] = now;

        SetWindowPos(main, IntPtr.Zero, 0, 0, m.Right - m.Left, newH, SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE | SWP_NOSENDCHANGING);
        log.Append("resize main (" + why + ") " + curH + "->" + newH + "; ");
    }

    // 메인 창의 크기가 바뀌었을 때, 그 크기가 "광고 띠를 포함하지 않은 새 크기"(최대화, 화면 가장자리 스냅,
    // 처음 실행)인지 "이미 늘려 둔 크기를 기준으로 바뀐 것"(이동, 위쪽 가장자리로 크기 조절, 최대화 해제)인지
    // 구분해서 필요할 때만 늘린다.
    static void KeepGrown(IntPtr main, int cut, StringBuilder log) {
        if (IsZoomed(main)) { OnMaximized(main, cut, log); return; }

        RECT m;
        GetWindowRect(main, out m);
        FakeMax fake;
        if (qtFakeMax.TryGetValue(main, out fake) && !SameRect(fake.Fake, m)) {
            qtFakeMax.Remove(main);   // 꽉 채운 창을 사용자가 옮기거나 크기를 바꿈 -> 이제 보통 창
        }
        RECT last;
        bool known = qtLastRect.TryGetValue(main, out last);
        int work = WorkBottomOf(main);
        if (known && SameRect(last, m)) {
            // 아래쪽 가장자리는 잘려 있어서 끌어서 맞출 수 없다. 그래서 창을 옮기거나 위쪽 가장자리로 크기를 바꾼 뒤
            // 마우스를 놓고 0.4초 지나면 한 번, 보이는 바닥을 작업표시줄에 딱 붙인다 (거리 상관없이).
            // 어떤 PC에서는 카톡이 DirectComposition으로 그려서 SetWindowRgn 잘라내기가 무시되고 광고 빈 띠가
            // 그대로 보인다. 바닥을 항상 작업표시줄에 붙여 두면 그 띠가 작업표시줄 뒤/화면 밖으로 가서 안 보인다.
            DateTime changedAt;
            if (qtSettled.Contains(main) || !qtChangedAt.TryGetValue(main, out changedAt)) return;
            if ((DateTime.Now - changedAt).TotalMilliseconds < 400) return;
            if ((GetAsyncKeyState(0x01 /* VK_LBUTTON */) & 0x8000) != 0) return;   // 아직 끄는 중
            qtSettled.Add(main);
            int gap = work - (m.Bottom - cut);
            if (gap != 0 && !IsZoomed(main)) {
                SetVisibleBottom(main, m, work, cut, log, "stick to taskbar, gap " + gap);
                GetWindowRect(main, out m);
                qtLastRect[main] = m;
            }
            return;
        }
        qtChangedAt[main] = DateTime.Now;
        qtSettled.Remove(main);

        int h = m.Bottom - m.Top;
        bool zoomed = IsZoomed(main);
        // 최대화/스냅된 창은 바닥이 작업표시줄 바로 위(+투명 테두리 8px 정도)에 온다.
        // 늘려 둔 창은 바닥이 그보다 cut(약 108px)만큼 아래에 있으므로 헷갈리지 않는다.
        bool nearWorkBottom = Math.Abs(m.Bottom - work) <= Px(main, 12);

        if (!known) {
            // 처음 본 창: 지금 크기는 광고 띠를 포함한 원래 크기.
            // 화면 높이에 가까운 창(85% 이상)이면 작업표시줄 위까지 꽉 채운다 (아래쪽 가장자리는 잘려 있어서
            // 끌어서 늘릴 수 없으므로, 카톡이 조금 작게 켜진 경우에도 꽉 차게).
            bool forced = DateTime.Now < qtForceFillUntil;   // 트레이 "내 모니터에 맞추기" 직후
            if (forced) {
                // 창 위쪽이 작업 영역 밖(화면 위로 벗어남 등)이면 작업 영역 맨 위로 옮긴다
                RECT wr = WorkRectOf(main);
                if (m.Top < wr.Top || m.Top > wr.Bottom - Px(main, 200)) {
                    SetWindowPos(main, IntPtr.Zero, m.Left, wr.Top, 0, 0, 0x0001 /* SWP_NOSIZE */ | SWP_NOZORDER | SWP_NOACTIVATE);
                    GetWindowRect(main, out m);
                }
            }
            int full = work - m.Top;
            bool fill = forced || zoomed || nearWorkBottom || (full > 0 && h * 100 >= full * 85);
            SetVisibleBottom(main, m, fill ? work : Math.Min(m.Bottom, work), cut, log, "first" + (fill ? ", fill" : ""));
        } else if (h == last.Bottom - last.Top) {
            // 높이 그대로(창 이동, 좌우 크기 조절): 늘려 둔 상태 유지
        } else if (zoomed || nearWorkBottom) {
            // 최대화/스냅: 윈도우가 광고 띠를 포함하지 않은 새 크기를 정했으므로 다시 늘린다
            SetVisibleBottom(main, m, work, cut, log, zoomed ? "maximized" : "snapped");
        } else if (m.Bottom - cut > work) {
            // 늘려 둔 크기 기준으로 바뀌었는데 보이는 부분이 작업표시줄 아래로 내려간 경우만 맞춘다
            SetVisibleBottom(main, m, work, cut, log, "cap");
        }
        // 그 밖(위쪽 가장자리로 크기 조절, 최대화 해제로 늘려 둔 크기로 복귀 등)은 이미 띠가 포함된 크기이므로 그대로 둔다.

        GetWindowRect(main, out m);
        qtLastRect[main] = m;
    }

    static void HideQtAds(List<IntPtr> tops, StringBuilder log) {
        var mains = new List<IntPtr>();
        foreach (var h in tops) {
            if (IsWindowVisible(h) && ClassOf(h).StartsWith("Qt") && IsMainTitle(TextOf(h))) mains.Add(h);
        }

        // 광고 창 찾기. 이전 실행이 이미 숨겨 둔 상태일 수 있으므로 보이는지 여부는 따지지 않고 위치/크기로만 판단한다.
        // 한 번 찾으면 이후엔 qtAdToMain으로 계속 추적.
        foreach (var h in tops) {
            if (qtAdToMain.ContainsKey(h)) continue;
            if (!ClassOf(h).StartsWith("Qt") || TextOf(h) != "KakaoTalkUI") continue;
            RECT r;
            GetWindowRect(h, out r);
            foreach (var main in mains) {
                RECT m;
                GetWindowRect(main, out m);
                if (IsBannerOf(r, m, ScaleOf(main))) {
                    qtAdToMain[h] = main;
                    qtAdCutH[h] = m.Bottom - r.Top;   // 광고 윗선 ~ 메인 창 바닥 (아래 투명 테두리 포함)
                    log.Append("found Qt ad window " + RectStr(r) + " in main " + RectStr(m) + (IsZoomed(main) ? " (maximized)" : "") + "; ");
                    break;
                }
            }
        }

        var cutMains = new HashSet<IntPtr>();
        foreach (var ad in new List<IntPtr>(qtAdToMain.Keys)) {
            IntPtr main = qtAdToMain[ad];
            if (!IsWindow(ad) || !IsWindow(main)) { qtAdToMain.Remove(ad); qtAdCutH.Remove(ad); continue; }
            // 최소화/트레이로 숨김 상태에서는 좌표가 의미 없으니 지금 상태를 그대로 유지
            if (IsIconic(main) || !IsWindowVisible(main)) { if (qtCut.ContainsKey(main)) cutMains.Add(main); continue; }

            if (IsWindowVisible(ad)) {
                RECT ar;
                GetWindowRect(ad, out ar);
                ShowWindow(ad, SW_HIDE);
                log.Append("hid Qt ad window " + RectStr(ar) + "; ");
            }

            int cut = qtAdCutH[ad];
            KeepGrown(main, cut, log);

            // 늘어난 아래쪽 띠를 잘라낸다. 크기가 바뀔 때마다 다시 적용.
            RECT m;
            GetWindowRect(main, out m);
            int w = m.Right - m.Left;
            int keepH = (m.Bottom - m.Top) - cut;
            int[] inset = SideInsetsOf(main, m);
            if (keepH <= 0 || w - inset[0] - inset[1] <= 0) continue;
            string sig = w + "x" + (m.Bottom - m.Top) + "@" + keepH + "/" + inset[0] + "," + inset[1];
            string old;
            if (!qtCutSig.TryGetValue(main, out old) || old != sig) {
                SetWindowRgn(main, CreateRectRgn(inset[0], 0, w - inset[1], keepH), true);   // 영역 핸들은 시스템 소유가 되므로 지우지 않는다
                if (old == null) log.Append("cut bottom " + cut + "px of main window; ");
                qtCutSig[main] = sig;
            }
            qtCut[main] = cut;
            cutMains.Add(main);
        }

        // 광고가 사라진 메인 창은 원래 모양/크기로 되돌린다
        foreach (var main in new List<IntPtr>(qtCut.Keys)) {
            if (cutMains.Contains(main)) continue;
            if (IsWindow(main)) { RestoreMain(main); log.Append("restored main window; "); }
            ForgetMain(main);
        }
    }

    static void ForgetMain(IntPtr main) {
        qtCut.Remove(main);
        qtCutSig.Remove(main);
        qtLastRect.Remove(main);
        qtLastGrowAt.Remove(main);
        qtGrowBurst.Remove(main);
        qtChangedAt.Remove(main);
        qtSettled.Remove(main);
        qtFakeMax.Remove(main);
    }

    // 잘라낸 영역을 풀고, 늘려 둔 만큼 다시 줄인다 (최대화 상태여도)
    static void RestoreMain(IntPtr main) {
        SetWindowRgn(main, IntPtr.Zero, true);
        int cut;
        FakeMax fm;
        if (qtFakeMax.TryGetValue(main, out fm) && qtCut.TryGetValue(main, out cut)) {
            // 꽉 채운 일반 창 -> 진짜 최대화로, 최대화 해제 시 크기는 늘리기 전 크기로
            RECT saved = fm.Saved;
            if (fm.SavedIncludesCut && saved.Bottom - saved.Top - cut > 0) saved.Bottom -= cut;
            var wp = new WINDOWPLACEMENT();
            wp.length = Marshal.SizeOf(typeof(WINDOWPLACEMENT));
            GetWindowPlacement(main, ref wp);
            wp.flags = 0;
            wp.showCmd = SW_SHOWMAXIMIZED;
            wp.rcNormalPosition = saved;
            SetWindowPlacement(main, ref wp);
            return;
        }
        if (qtLastRect.ContainsKey(main) && qtCut.TryGetValue(main, out cut)) {
            RECT m;
            GetWindowRect(main, out m);
            int h = m.Bottom - m.Top;
            if (h - cut > 0) SetWindowPos(main, IntPtr.Zero, 0, 0, m.Right - m.Left, h - cut, SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE | SWP_NOSENDCHANGING);
        }
    }

    static DateTime qtForceFillUntil = DateTime.MinValue;

    // 트레이 "내 모니터에 맞추기": 지금까지 맞춘 상태를 모두 풀고(광고 창은 숨긴 채로) 처음부터 다시 찾는다.
    // 3초 안에 다시 찾은 메인 창은 크기와 상관없이 지금 모니터의 작업표시줄 위까지 채운다.
    public static void Refit() {
        foreach (var main in new List<IntPtr>(qtCut.Keys)) { if (IsWindow(main)) RestoreMain(main); ForgetMain(main); }
        qtAdToMain.Clear();
        qtAdCutH.Clear();
        qtForceFillUntil = DateTime.Now.AddSeconds(3);
    }

    // 트레이 알림용 결과 요약
    public static string Status() {
        if (qtCut.Count == 0)
            return "새 카카오톡 메인 창이나 광고를 찾지 못했습니다. 카카오톡 메인 창을 연 뒤 다시 눌러 주세요. (예전 카카오톡은 맞출 필요가 없습니다)";
        var sb = new StringBuilder();
        foreach (var main in qtCut.Keys) {
            RECT m;
            GetWindowRect(main, out m);
            int gap = WorkBottomOf(main) - (m.Bottom - qtCut[main]);
            if (Math.Abs(gap) <= 1) sb.Append("광고를 숨기고 창을 작업표시줄 위까지 맞췄습니다.");
            else sb.Append("광고는 숨겼지만 창 아래 끝이 작업표시줄과 " + Math.Abs(gap) + "px 떨어져 있습니다.");
            sb.Append(" (배율 " + (int)Math.Round(ScaleOf(main) * 100) + "%)");
            break;
        }
        return sb.ToString();
    }

    // 프로그램 종료 시: 잘라내고 늘린 메인 창과 숨긴 광고 창을 원래대로
    public static void RestoreAll() {
        foreach (var main in new List<IntPtr>(qtCut.Keys)) { if (IsWindow(main)) RestoreMain(main); ForgetMain(main); }
        foreach (var ad in qtAdToMain.Keys) { if (IsWindow(ad)) ShowWindow(ad, SW_SHOWNA); }
        qtAdToMain.Clear();
        qtAdCutH.Clear();
    }

    // 실제로 뭔가 바꿨으면 그 내용을(로그용), 아니면 빈 문자열을 돌려준다.
    public static string HideAds(int[] pids) {
        var pidSet = new HashSet<int>(pids);
        var tops = new List<IntPtr>();
        EnumWindows((h, l) => {
            uint pid;
            GetWindowThreadProcessId(h, out pid);
            if (pidSet.Contains((int)pid)) tops.Add(h);
            return true;
        }, IntPtr.Zero);

        var log = new StringBuilder();
        var adRects = new List<RECT>();

        foreach (var main in tops) {
            IntPtr view = IntPtr.Zero, adSlot = IntPtr.Zero;
            for (IntPtr c = FindWindowEx(main, IntPtr.Zero, null, null); c != IntPtr.Zero; c = FindWindowEx(main, c, null, null)) {
                string t = TextOf(c);
                if (t.StartsWith("OnlineMainView")) view = c;
                else if (t.Length == 0 && ClassOf(c) == "EVA_ChildWindow") adSlot = c;
            }
            if (view == IntPtr.Zero || adSlot == IntPtr.Zero) continue;   // 메인 창이 아님

            RECT ad;
            GetWindowRect(adSlot, out ad);   // 숨긴 뒤에도 위치는 그대로 남아 있다
            adRects.Add(ad);
            if (IsWindowVisible(adSlot)) {
                ShowWindow(adSlot, SW_HIDE);
                log.Append("hid ad slot; ");
            }

            RECT vr;
            GetWindowRect(view, out vr);
            int wantH = ad.Bottom - vr.Top;
            if (wantH > 0 && vr.Bottom - vr.Top != wantH) {
                SetWindowPos(view, IntPtr.Zero, 0, 0, vr.Right - vr.Left, wantH, SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE);
                log.Append("stretched list " + (vr.Bottom - vr.Top) + "->" + wantH + "; ");
            }
        }

        HideQtAds(tops, log);

        // 광고 자리와 위치가 정확히 같은 제목 없는 카톡 창만 숨긴다 (이모티콘 창 등 다른 팝업은 건드리지 않음)
        foreach (var h in tops) {
            if (!IsWindowVisible(h) || TextOf(h).Length != 0 || ClassOf(h) != "EVA_Window_Dblclk") continue;
            RECT r;
            GetWindowRect(h, out r);
            foreach (var a in adRects) {
                if (r.Left == a.Left && r.Top == a.Top && r.Right == a.Right && r.Bottom == a.Bottom) {
                    ShowWindow(h, SW_HIDE);
                    log.Append("hid ad popup; ");
                    break;
                }
            }
        }
        return log.ToString();
    }
}
"@

$LWA_ALPHA      = 0x2
$RGN_DIFF       = 4
$HWND_TOPMOST   = [IntPtr]::new(-1)
$SWP_NOACTIVATE = 0x0010

# Windows 10 2004(빌드 19041)부터 지원. 오버레이 창 자체를 화면 캡처에서 제외시켜서
# 내 화면에는 평소처럼 어둡게 보이되, 녹화/화면공유 쪽에는 전혀 찍히지 않게 한다.
$WDA_EXCLUDEFROMCAPTURE = 0x00000011
$script:supportsExcludeFromCapture = [Environment]::OSVersion.Version.Build -ge 19041

$script:overlays = @{}   # hwnd(문자열) -> [PSCustomObject]@{ Form }
$script:lastClipSig = @{}   # hwnd(문자열) -> 마지막으로 기록한 클리핑 상태 (debug.log 중복 방지)
$script:lastChildDump = @{}     # hwnd(문자열) -> 마지막으로 기록한 자식 창 구조
$script:lastChildDumpAt = @{}   # hwnd(문자열) -> 마지막으로 자식 창 구조를 확인한 시각

Write-DebugLog "START"
foreach ($s in [System.Windows.Forms.Screen]::AllScreens) {
    Write-DebugLog ("  screen {0} primary={1} bounds={2}" -f $s.DeviceName, $s.Primary, $s.Bounds)
}

function New-OverlayEntry {
    $form = New-Object OverlayForm
    $null = $form.Handle
    if ($script:supportsExcludeFromCapture) {
        if (-not [Win32Extra]::SetWindowDisplayAffinity($form.Handle, $WDA_EXCLUDEFROMCAPTURE)) {
            Write-DebugLog "SetWindowDisplayAffinity(WDA_EXCLUDEFROMCAPTURE) 실패"
        }
    }
    return [PSCustomObject]@{ Form = $form }
}

# ---- Ctrl+C 처리를 UI 스레드로 안전하게 넘기기 위한 숨은 더미 폼 ----
$script:pumpForm = New-Object System.Windows.Forms.Form
$script:pumpForm.ShowInTaskbar = $false
$script:pumpForm.WindowState = 'Minimized'
$null = $script:pumpForm.Handle

# ---- 트레이 아이콘 & 메뉴 ----
$trayIcon = New-Object System.Windows.Forms.NotifyIcon
$iconPath = Join-Path $PSScriptRoot "icon.ico"
if (Test-Path $iconPath) {
    $trayIcon.Icon = New-Object System.Drawing.Icon($iconPath)
} else {
    $trayIcon.Icon = [System.Drawing.SystemIcons]::Application
}
$trayIcon.Visible = $true

$trayMenu = New-Object System.Windows.Forms.ContextMenuStrip

# --- 정보 ---
$infoItem = New-Object System.Windows.Forms.ToolStripMenuItem("정보")
$infoItem.Add_Click({
    [System.Windows.Forms.MessageBox]::Show(
        "Made by 이현섭, 유태정 (Eddie Yoo)`nVersion: Version $($script:AppVersion) (New Version)",
        "정보",
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Information
    ) | Out-Null
})
$trayMenu.Items.Add($infoItem) | Out-Null
$trayMenu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null

# --- 밝기 서브메뉴 ---
$brightnessMenu = New-Object System.Windows.Forms.ToolStripMenuItem("밝기")
$trayMenu.Items.Add($brightnessMenu) | Out-Null
$percents = 0,10,20,30,40,50,60,70,80,90
$script:percentItems = @{}
foreach ($p in $percents) {
    $label = if ($p -eq 0) { "끄기" } else { "$p%" }
    $item = New-Object System.Windows.Forms.ToolStripMenuItem($label)
    $item.Tag = $p
    $item.Add_Click({
        param($sender, $e)
        $script:currentPercent = [int]$sender.Tag
        foreach ($kv in $script:percentItems.GetEnumerator()) { $kv.Value.Checked = ($kv.Key -eq $script:currentPercent) }
        Update-TrayChecksAndText
        Save-Settings
    })
    $brightnessMenu.DropDownItems.Add($item) | Out-Null
    $script:percentItems[$p] = $item
}

# --- 반응속도 서브메뉴 ---
$speedMenu = New-Object System.Windows.Forms.ToolStripMenuItem("반응속도")
$trayMenu.Items.Add($speedMenu) | Out-Null
$speedOptions = [ordered]@{
    "매우 빠름 (8ms)"   = 8
    "빠름 (16ms)"       = 16
    "보통 (33ms)"       = 33
    "느림 (66ms)"       = 66
    "매우 느림 (100ms)" = 100
}
$script:speedItems = @{}
foreach ($label in $speedOptions.Keys) {
    $ms = $speedOptions[$label]
    $item = New-Object System.Windows.Forms.ToolStripMenuItem($label)
    $item.Tag = $ms
    $item.Add_Click({
        param($sender, $e)
        $script:currentPollMs = [int]$sender.Tag
        $timer.Interval = $script:currentPollMs
        foreach ($kv in $script:speedItems.GetEnumerator()) { $kv.Value.Checked = ($kv.Key -eq $script:currentPollMs) }
        Update-TrayChecksAndText
        Save-Settings
    })
    $speedMenu.DropDownItems.Add($item) | Out-Null
    $script:speedItems[$ms] = $item
}

# --- 내 모니터에 맞추기 (새 카카오톡: 광고 창을 다시 찾고 지금 모니터의 작업표시줄 위까지 다시 맞춘다) ---
$fitItem = New-Object System.Windows.Forms.ToolStripMenuItem("내 모니터에 맞추기")
$script:fitResultTimer = New-Object System.Windows.Forms.Timer
$script:fitResultTimer.Interval = 1500   # 메인 타이머가 다시 찾아 맞출 시간
$script:fitResultTimer.Add_Tick({
    $script:fitResultTimer.Stop()
    try {
        $msg = [KakaoAd]::Status()
        Write-DebugLog ("refit result: " + $msg)
        $script:balloonIsUpdate = $false
        $trayIcon.ShowBalloonTip(5000, "내 모니터에 맞추기", $msg, [System.Windows.Forms.ToolTipIcon]::Info)
    } catch { Write-DebugLog ("REFIT STATUS ERROR: " + $_.Exception.ToString()) }
})
$fitItem.Add_Click({
    try {
        Write-DebugLog "refit requested from tray"
        [KakaoAd]::Refit()
        $script:fitResultTimer.Start()
    } catch { Write-DebugLog ("REFIT ERROR: " + $_.Exception.ToString()) }
})
$trayMenu.Items.Add($fitItem) | Out-Null

# --- 최신 버전 확인 (깃허브 최신 릴리스와 비교해서, 새 버전이면 내려받아 바꾸고 다시 시작) ---
$updateItem = New-Object System.Windows.Forms.ToolStripMenuItem("최신 버전 확인")
$updateItem.Add_Click({
    try { Invoke-UpdateCheck } catch { Write-DebugLog ("UPDATE ERROR: " + $_.Exception.ToString()) }
})
$trayMenu.Items.Add($updateItem) | Out-Null

$trayMenu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null

# 앞으로 메뉴 항목을 추가할 때는 반드시 이 지점(종료 추가) 이전에 넣을 것 -
# 종료는 항상 메뉴 맨 아래에 고정되어야 한다.
$exitItem = New-Object System.Windows.Forms.ToolStripMenuItem("종료")
$trayMenu.Items.Add($exitItem) | Out-Null

$trayIcon.ContextMenuStrip = $trayMenu

function Update-TrayChecksAndText {
    foreach ($kv in $script:percentItems.GetEnumerator()) { $kv.Value.Checked = ($kv.Key -eq $script:currentPercent) }
    foreach ($kv in $script:speedItems.GetEnumerator()) { $kv.Value.Checked = ($kv.Key -eq $script:currentPollMs) }
    $label = if ($script:currentPercent -eq 0) { "끔" } else { "$($script:currentPercent)%" }
    $trayIcon.Text = "카카오톡 다크모드 ($label / $($script:currentPollMs)ms)"
}
Update-TrayChecksAndText

# ---- PID 캐시 (Get-Process 비용을 아끼기 위해 주기적으로만 갱신) ----
$script:kakaoPidSet = @{}
$script:lastPidRefresh = [DateTime]::MinValue

function Refresh-KakaoPidsIfNeeded {
    if (((Get-Date) - $script:lastPidRefresh).TotalMilliseconds -ge 2500 -or $script:kakaoPidSet.Count -eq 0) {
        $newSet = @{}
        # KakaoTalk: 기존 Win32 버전 / KakaoTalkUI: Qt 기반 새 버전
        # (AppData\Local\Programs\Kakao\KakaoTalk\bin\KakaoTalkUI.exe)
        foreach ($p in (Get-Process -Name "KakaoTalk", "KakaoTalkUI" -ErrorAction SilentlyContinue)) { $newSet[$p.Id] = $true }
        $script:kakaoPidSet = $newSet
        $script:lastPidRefresh = Get-Date
    }
}

# ---- 메인 타이머 ----
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = $script:currentPollMs
$timer.Add_Tick({
  try {
    # 광고 숨기기는 밝기를 '끄기'로 해도 계속 동작하도록 밝기 처리보다 먼저 한다.
    Refresh-KakaoPidsIfNeeded
    if ($script:kakaoPidSet.Count -gt 0) {
        $adLog = [KakaoAd]::HideAds([int[]]@($script:kakaoPidSet.Keys))
        if ($adLog) { Write-DebugLog ("ad: " + $adLog) }
    }

    if ($script:currentPercent -le 0) {
        # 꺼짐 상태: 남아있는 오버레이가 있으면 다 숨기고 리턴
        foreach ($entry in $script:overlays.Values) {
            if (-not $entry.Form.IsDisposed -and $entry.Form.Visible) { $entry.Form.Hide() }
        }
        return
    }

    $alphaByte = [byte]([Math]::Round($script:currentPercent * 255.0 / 100.0))

    $allHwnds = [Win32]::GetAllVisibleWindowsZOrder()

    $ownHandles = @{}
    foreach ($entry in $script:overlays.Values) {
        if (-not $entry.Form.IsDisposed) { $ownHandles[$entry.Form.Handle.ToInt64()] = $true }
    }
    if (-not $script:pumpForm.IsDisposed) { $ownHandles[$script:pumpForm.Handle.ToInt64()] = $true }

    $validKeys = @{}
    $higherRectsAll = @()

    foreach ($h in $allHwnds) {
        if ($ownHandles.ContainsKey($h.ToInt64())) { continue }

        $rect = New-Object Win32+RECT
        if (-not [Win32]::GetWindowRect($h, [ref]$rect)) { continue }
        $w = $rect.Right - $rect.Left
        # 광고 띠를 잘라낸 새 카톡 메인 창은 보이는 부분만큼만 오버레이/겹침 계산에 쓴다
        $cut = [KakaoAd]::CutOf($h)
        if ($cut -gt 0) { $rect.Bottom -= $cut }
        $ht = $rect.Bottom - $rect.Top
        if ($w -le 0 -or $ht -le 0) { continue }

        $procId = 0
        [Win32]::GetWindowThreadProcessId($h, [ref]$procId) | Out-Null
        $isKakao = $script:kakaoPidSet.ContainsKey($procId)

        if ($isKakao -and $w -gt $MinWindowSize -and $ht -gt $MinWindowSize) {
            $key = $h.ToString()
            $validKeys[$key] = $true

            # 광고 배너 위치를 찾기 위한 진단: 카톡 창 안의 자식 창 구조를 2초마다 확인해서
            # 바뀌었을 때만 debug.log에 남긴다 (광고는 창이 뜬 뒤 늦게 로드되기도 함).
            $now = Get-Date
            if (-not $script:lastChildDumpAt.ContainsKey($key) -or ($now - $script:lastChildDumpAt[$key]).TotalSeconds -ge 2) {
                $script:lastChildDumpAt[$key] = $now
                $dump = [Win32]::DumpChildren($h)
                if ($script:lastChildDump[$key] -ne $dump) {
                    $script:lastChildDump[$key] = $dump
                    Write-DebugLog ("children of kakao hwnd={0} class={1} title='{2}' size={3}x{4}:`r`n{5}" -f $h, [Win32]::GetClassNameOf($h), [Win32]::GetTitleOf($h), $w, $ht, $dump)
                }
            }

            if (-not $script:overlays.ContainsKey($key)) {
                $script:overlays[$key] = New-OverlayEntry
            }
            $entry = $script:overlays[$key]

            if (-not $entry.Form.IsDisposed) {
                [Win32Extra]::SetLayeredWindowAttributes($entry.Form.Handle, 0, $alphaByte, $LWA_ALPHA) | Out-Null
                [Win32Extra]::SetWindowPos($entry.Form.Handle, $HWND_TOPMOST, $rect.Left, $rect.Top, $w, $ht, $SWP_NOACTIVATE) | Out-Null

                $overlapping = @()
                if (-not $DisableClipping) {
                    foreach ($hrItem in $higherRectsAll) {
                        $hr = $hrItem.Rect
                        $ix1 = [Math]::Max($rect.Left, $hr.Left)
                        $iy1 = [Math]::Max($rect.Top, $hr.Top)
                        $ix2 = [Math]::Min($rect.Right, $hr.Right)
                        $iy2 = [Math]::Min($rect.Bottom, $hr.Bottom)
                        if ($ix2 -gt $ix1 -and $iy2 -gt $iy1) { $overlapping += $hrItem }
                    }
                }

                # 어떤 창 때문에 오버레이가 잘렸는지 debug.log에 남긴다 (바뀔 때만 기록).
                $clipSig = ($overlapping | ForEach-Object {
                    "[{0} '{1}' L{2},T{3},R{4},B{5}]" -f [Win32]::GetClassNameOf($_.Hwnd), [Win32]::GetTitleOf($_.Hwnd), $_.Rect.Left, $_.Rect.Top, $_.Rect.Right, $_.Rect.Bottom
                }) -join " "
                $kakaoSig = "L{0},T{1},R{2},B{3}" -f $rect.Left, $rect.Top, $rect.Right, $rect.Bottom
                if ($script:lastClipSig[$key] -ne "$kakaoSig|$clipSig") {
                    $script:lastClipSig[$key] = "$kakaoSig|$clipSig"
                    if ($overlapping.Count -gt 0) { Write-DebugLog ("kakao({0}) clipped by: {1}" -f $kakaoSig, $clipSig) }
                }

                if ($overlapping.Count -gt 0) {
                    if ($DebugClipping) {
                        Write-Host ("[DEBUG] hwnd={0} 이(가) {1}개 창과 겹쳐서 클리핑됨:" -f $h, $overlapping.Count)
                        foreach ($hrItem in $overlapping) {
                            $cls = [Win32]::GetClassNameOf($hrItem.Hwnd)
                            Write-Host ("    -> hwnd={0} class={1} Rect=(L{2},T{3},R{4},B{5})" -f $hrItem.Hwnd, $cls, $hrItem.Rect.Left, $hrItem.Rect.Top, $hrItem.Rect.Right, $hrItem.Rect.Bottom)
                        }
                    }
                    $ownRgn = [Win32Extra]::CreateRectRgn(0, 0, $w, $ht)
                    foreach ($hrItem in $overlapping) {
                        $hr = $hrItem.Rect
                        $lx1 = $hr.Left - $rect.Left; $ly1 = $hr.Top - $rect.Top
                        $lx2 = $hr.Right - $rect.Left; $ly2 = $hr.Bottom - $rect.Top
                        $subRgn = [Win32Extra]::CreateRectRgn($lx1, $ly1, $lx2, $ly2)
                        [Win32Extra]::CombineRgn($ownRgn, $ownRgn, $subRgn, $RGN_DIFF) | Out-Null
                        [Win32Extra]::DeleteObject($subRgn) | Out-Null
                    }
                    [Win32Extra]::SetWindowRgn($entry.Form.Handle, $ownRgn, $true) | Out-Null
                } else {
                    [Win32Extra]::SetWindowRgn($entry.Form.Handle, [IntPtr]::Zero, $true) | Out-Null
                }

                if (-not $entry.Form.Visible) { $entry.Form.Show() }
            }
        }

        $higherRectsAll += [PSCustomObject]@{ Hwnd = $h; Rect = $rect }
    }

    $staleKeys = @()
    foreach ($key in $script:overlays.Keys) {
        if (-not $validKeys.ContainsKey($key)) { $staleKeys += $key }
    }
    foreach ($key in $staleKeys) {
        $entry = $script:overlays[$key]
        if (-not $entry.Form.IsDisposed) { $entry.Form.Close() }
        $script:overlays.Remove($key)
        $script:lastClipSig.Remove($key)
        $script:lastChildDump.Remove($key)
        $script:lastChildDumpAt.Remove($key)
    }
  } catch {
    Write-DebugLog ("TICK ERROR: " + $_.Exception.ToString())
  }
})

# ---- 안전한 종료 절차 ----
$script:isShuttingDown = $false
function Stop-Overlay {
    if ($script:isShuttingDown) { return }
    $script:isShuttingDown = $true
    $timer.Stop()
    try { [KakaoAd]::RestoreAll() } catch { Write-DebugLog ("RestoreAll ERROR: " + $_.Exception.ToString()) }
    $trayIcon.Visible = $false
    $trayIcon.Dispose()
    foreach ($entry in $script:overlays.Values) {
        if (-not $entry.Form.IsDisposed) { $entry.Form.Close() }
    }
    $script:overlays.Clear()
    if (-not $script:pumpForm.IsDisposed) { $script:pumpForm.Close() }
    [System.Windows.Forms.Application]::Exit()
}

$exitItem.Add_Click({ Stop-Overlay })

[Console]::add_CancelKeyPress({
    param($eventSource, $eventArgs)
    $eventArgs.Cancel = $true
    if (-not $script:pumpForm.IsDisposed) {
        $script:pumpForm.BeginInvoke([Action]{ Stop-Overlay }) | Out-Null
    }
})

# ---- 자동 버전 확인 ----
# 켜고 15초 뒤(부팅 직후엔 인터넷이 아직 안 붙어 있을 수 있음), 그 뒤로는 하루에 한 번 깃허브 최신 버전을 확인한다.
# 구버전이면 트레이 알림을 띄우고, 알림을 누르면 "최신 버전 확인"과 같은 업데이트 창을 연다.
# 실패해도 조용히 넘어간다 (다음 확인 때 다시 시도).
$script:balloonIsUpdate = $false
$trayIcon.add_BalloonTipClicked({
    if ($script:balloonIsUpdate) {
        $script:balloonIsUpdate = $false
        try { Invoke-UpdateCheck } catch { Write-DebugLog ("UPDATE ERROR: " + $_.Exception.ToString()) }
    }
})
$script:autoUpdateTimer = New-Object System.Windows.Forms.Timer
$script:autoUpdateTimer.Interval = 15000
$script:autoUpdateTimer.Add_Tick({
    $script:autoUpdateTimer.Interval = 24 * 60 * 60 * 1000
    try {
        $rel = Get-LatestRelease
        if (-not $rel) { return }
        $latest  = Get-VersionObj $rel.tag_name
        $current = Get-VersionObj $script:AppVersion
        if ($latest -and $current -and $latest -gt $current) {
            Write-DebugLog ("auto check: new version {0} (current v{1})" -f $rel.tag_name, $script:AppVersion)
            $script:balloonIsUpdate = $true
            $trayIcon.ShowBalloonTip(15000, "카카오톡 디머 업데이트",
                ("구버전을 사용중입니다. 최신버전으로 업데이트 해주세요.`n(지금 v{0} → 최신 {1}) 이 알림을 누르면 업데이트할 수 있습니다." -f $script:AppVersion, $rel.tag_name),
                [System.Windows.Forms.ToolTipIcon]::Info)
        }
    } catch { Write-DebugLog ("AUTO UPDATE CHECK ERROR: " + $_.Exception.ToString()) }
})
$script:autoUpdateTimer.Start()

$timer.Start()
[System.Windows.Forms.Application]::Run()
