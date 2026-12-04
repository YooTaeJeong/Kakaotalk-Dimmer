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
    // 별도 창(약 400x100)이 그린다. 광고 창을 숨기면 메인 창이 비워 둔 회색 띠가 남는데, 화면을 Qt가 직접
    // 그려서 목록을 늘릴 방법이 없으므로 SetWindowRgn으로 메인 창의 그 띠 부분을 잘라내 안 보이게 한다.
    [DllImport("user32.dll")] static extern bool IsWindow(IntPtr hWnd);
    [DllImport("user32.dll")] static extern bool IsIconic(IntPtr hWnd);
    [DllImport("user32.dll")] static extern int SetWindowRgn(IntPtr hWnd, IntPtr hRgn, bool bRedraw);
    [DllImport("gdi32.dll")] static extern IntPtr CreateRectRgn(int x1, int y1, int x2, int y2);
    [DllImport("user32.dll")] static extern bool IsZoomed(IntPtr hWnd);
    [DllImport("user32.dll")] static extern IntPtr MonitorFromWindow(IntPtr hWnd, uint flags);
    [DllImport("user32.dll")] static extern bool GetMonitorInfo(IntPtr hMonitor, ref MONITORINFO info);
    [StructLayout(LayoutKind.Sequential)]
    public struct MONITORINFO { public int cbSize; public RECT rcMonitor; public RECT rcWork; public uint dwFlags; }
    const int SW_SHOWNA = 8;

    // 창이 있는 모니터의 작업 영역(작업표시줄 제외) 아래쪽 y좌표
    static int WorkBottomOf(IntPtr hWnd) {
        var mi = new MONITORINFO();
        mi.cbSize = Marshal.SizeOf(typeof(MONITORINFO));
        if (!GetMonitorInfo(MonitorFromWindow(hWnd, 2 /* MONITOR_DEFAULTTONEAREST */), ref mi)) return int.MaxValue;
        return mi.rcWork.Bottom;
    }

    static readonly Dictionary<IntPtr, IntPtr> qtAdToMain = new Dictionary<IntPtr, IntPtr>();  // 광고 창 -> 메인 창
    static readonly Dictionary<IntPtr, int> qtAdCutH = new Dictionary<IntPtr, int>();          // 광고 창 -> 잘라낼 높이(px)
    static readonly Dictionary<IntPtr, int[]> qtAdInset = new Dictionary<IntPtr, int[]>();     // 광고 창 -> 메인 창 좌/우 보이지 않는 테두리(px)
    static readonly Dictionary<IntPtr, int> qtCut = new Dictionary<IntPtr, int>();             // 메인 창 -> 잘라낸 아래쪽 높이(px)
    static readonly Dictionary<IntPtr, string> qtCutSig = new Dictionary<IntPtr, string>();    // 메인 창 -> 마지막으로 적용한 크기/위치
    static readonly Dictionary<IntPtr, int> qtGrownH = new Dictionary<IntPtr, int>();          // 메인 창 -> 잘라낸 만큼 늘려 둔 뒤의 실제 높이

    // 오버레이도 잘라낸 만큼 줄여야 바탕화면 쪽을 어둡게 칠하지 않는다.
    public static int CutOf(IntPtr main) { int v; return qtCut.TryGetValue(main, out v) ? v : 0; }

    // 알림 팝업 등 같은 제목의 다른 창을 건드리지 않도록 "메인 창 안, 바닥에 붙어 있고, 폭이 거의 같은" 창만 광고로 본다.
    static bool IsBannerOf(RECT r, RECT m) {
        bool inside = r.Left >= m.Left && r.Right <= m.Right && r.Top >= m.Top && r.Bottom <= m.Bottom;
        bool atBottom = m.Bottom - r.Bottom <= 20;
        bool bannerSized = (r.Bottom - r.Top) <= 150 && (r.Right - r.Left) >= (m.Right - m.Left) - 40;
        return inside && atBottom && bannerSized;
    }

    static void HideQtAds(List<IntPtr> tops, StringBuilder log) {
        var mains = new List<IntPtr>();
        foreach (var h in tops) {
            if (IsWindowVisible(h) && ClassOf(h).StartsWith("Qt") && TextOf(h) == "카카오톡") mains.Add(h);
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
                if (IsBannerOf(r, m)) {
                    qtAdToMain[h] = main;
                    qtAdCutH[h] = m.Bottom - r.Top;   // 광고 윗선 ~ 메인 창 바닥 (창 테두리 포함)
                    // 메인 창은 좌우/아래에 크기 조절용 투명 테두리(약 8px)가 있다. 영역에 이 테두리를 포함하면
                    // DWM 대신 옛날식 굵은 테두리가 그려질 수 있어서, 광고 폭(=실제로 보이는 폭)만 남긴다.
                    qtAdInset[h] = new int[] { r.Left - m.Left, m.Right - r.Right };
                    log.Append("found Qt ad window " + (r.Right - r.Left) + "x" + (r.Bottom - r.Top) + "; ");
                    break;
                }
            }
        }

        var cutMains = new HashSet<IntPtr>();
        foreach (var ad in new List<IntPtr>(qtAdToMain.Keys)) {
            IntPtr main = qtAdToMain[ad];
            if (!IsWindow(ad) || !IsWindow(main)) { qtAdToMain.Remove(ad); qtAdCutH.Remove(ad); qtAdInset.Remove(ad); continue; }
            // 최소화/트레이로 숨김 상태에서는 좌표가 의미 없으니 지금 상태를 그대로 유지
            if (IsIconic(main) || !IsWindowVisible(main)) { if (qtCut.ContainsKey(main)) cutMains.Add(main); continue; }

            if (IsWindowVisible(ad)) { ShowWindow(ad, SW_HIDE); log.Append("hid Qt ad window; "); }

            // 숨긴 광고 창의 좌표는 카톡이 갱신하지 않을 수 있으므로, 처음 잰 높이를 메인 창 바닥 기준으로 쓴다.
            // 창 크기가 바뀌면 다시 적용.
            RECT m;
            GetWindowRect(main, out m);
            int cut = qtAdCutH[ad];
            int[] inset = qtAdInset[ad];

            // 잘라낸 만큼 창을 아래로 늘려서, 보이는 크기는 그대로 두고 목록이 광고 자리까지 보이게 한다.
            // 최대화 상태에서는 늘릴 수 없으니 잘라내기만 한다.
            if (!IsZoomed(main)) {
                int curH = m.Bottom - m.Top;
                int grownH;
                bool grown = qtGrownH.TryGetValue(main, out grownH);
                if (!grown || grownH != curH) {
                    // 이미 늘려 둔 창의 높이가 바뀐 경우(사용자가 위쪽 가장자리로 크기 조절 등)엔 잘린 띠가 포함된 높이다.
                    int visible = grown ? curH - cut : curH;
                    // 카톡이 늘어난 크기를 기억했다가 다시 켜져도 계속 커지지 않도록, 보이는 부분은 화면 아래를 넘지 않게
                    visible = Math.Min(visible, WorkBottomOf(main) - m.Top);
                    if (visible > 0) {
                        int newH = visible + cut;
                        if (newH != curH) {
                            SetWindowPos(main, IntPtr.Zero, 0, 0, m.Right - m.Left, newH, SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE);
                            log.Append("grew main window " + curH + "->" + newH + "; ");
                        }
                        GetWindowRect(main, out m);   // 윈도우가 최대 크기를 제한했을 수 있으니 실제 결과를 기억
                        qtGrownH[main] = m.Bottom - m.Top;
                    }
                }
            }

            int w = m.Right - m.Left;
            int keepH = (m.Bottom - m.Top) - cut;
            if (keepH <= 0 || w - inset[0] - inset[1] <= 0) continue;
            string sig = w + "x" + (m.Bottom - m.Top) + "@" + keepH;
            string old;
            if (!qtCutSig.TryGetValue(main, out old) || old != sig) {
                SetWindowRgn(main, CreateRectRgn(inset[0], 0, w - inset[1], keepH), true);   // 영역 핸들은 시스템 소유가 되므로 지우지 않는다
                qtCutSig[main] = sig;
                log.Append("cut bottom " + cut + "px of main window; ");
            }
            qtCut[main] = cut;
            cutMains.Add(main);
        }

        // 광고가 사라진 메인 창은 원래 모양/크기로 되돌린다
        foreach (var main in new List<IntPtr>(qtCut.Keys)) {
            if (cutMains.Contains(main)) continue;
            if (IsWindow(main)) { RestoreMain(main); log.Append("restored main window; "); }
            qtCut.Remove(main);
            qtCutSig.Remove(main);
            qtGrownH.Remove(main);
        }
    }

    // 잘라낸 영역을 풀고, 늘려 둔 만큼 다시 줄인다
    static void RestoreMain(IntPtr main) {
        SetWindowRgn(main, IntPtr.Zero, true);
        int grownH, cut;
        if (qtGrownH.TryGetValue(main, out grownH) && qtCut.TryGetValue(main, out cut) && !IsZoomed(main)) {
            RECT m;
            GetWindowRect(main, out m);
            int h = m.Bottom - m.Top;
            if (h - cut > 0) SetWindowPos(main, IntPtr.Zero, 0, 0, m.Right - m.Left, h - cut, SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE);
        }
    }

    // 프로그램 종료 시: 잘라내고 늘린 메인 창과 숨긴 광고 창을 원래대로
    public static void RestoreAll() {
        foreach (var main in qtCut.Keys) { if (IsWindow(main)) RestoreMain(main); }
        foreach (var ad in qtAdToMain.Keys) { if (IsWindow(ad)) ShowWindow(ad, SW_SHOWNA); }
        qtCut.Clear();
        qtCutSig.Clear();
        qtGrownH.Clear();
        qtAdToMain.Clear();
        qtAdCutH.Clear();
        qtAdInset.Clear();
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
        "Made by 이현섭, 유태정 (Eddie Yoo)`nVersion: Version 3.0.0 (New Version)",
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

$timer.Start()
[System.Windows.Forms.Application]::Run()
