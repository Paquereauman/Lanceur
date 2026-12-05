# Barre de recherche posee dans la barre des taches Windows.
# Clique dedans (ou touche Windows seule, ou Ctrl+Alt+Espace), tape, Entree pour lancer.

# ---- Reglages (en pixels "logiques", a 100 % de zoom) ----
$Largeur       = 200     # largeur de la barre de recherche
$MargeDroite   = 290     # utilise seulement si la zone de l'horloge est introuvable
$ToucheWindows = $true   # appui seul sur la touche Windows = ouvre la barre (au lieu du menu Demarrer ; Ctrl+Echap l'ouvre toujours)
$MasquerDemarrer = $false   # cache le bouton Demarrer de la barre des taches (toujours cache quand la barre est a gauche)
# Gauche / droite : clic droit sur la barre (memorise dans %APPDATA%\Lanceur\reglages.json)
# ----------------------------------------------------------

# Une seule instance
$mutex = New-Object Threading.Mutex($false, 'Local\LanceurBarre')
if (-not $mutex.WaitOne(0)) { exit }

# Si on a quitte la barre volontairement, la tache de relance automatique ne la rouvre pas avant le prochain demarrage du PC
$stopFlag = Join-Path $env:APPDATA 'Lanceur\arret_volontaire'
if (Test-Path $stopFlag) {
    $boot = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime
    if ((Get-Item $stopFlag).LastWriteTime -gt $boot -and $args -notcontains '-force') { exit }
    Remove-Item $stopFlag -Force -ErrorAction SilentlyContinue
}

$chronoDemarrage = [Diagnostics.Stopwatch]::StartNew()   # temps de demarrage notes dans le journal
Add-Type -AssemblyName System.Windows.Forms, System.Drawing

# Les parties en C# sont compilees une fois dans %APPDATA%\Lanceur\cache puis reutilisees (compiler prend des secondes
# juste apres l'ouverture de session). Un code modifie donne une nouvelle DLL, nommee d'apres son contenu.
function Import-CSharp([string]$nom, [string]$code, [string[]]$refs = @()) {
    $cache = Join-Path $env:APPDATA 'Lanceur\cache'
    $sha = [Security.Cryptography.SHA256]::Create()
    $h = -join ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($code + '|' + ($refs -join ',')))[0..5] | ForEach-Object { '{0:x2}' -f $_ })
    $dll = Join-Path $cache "$nom-$h.dll"
    if (-not (Test-Path -LiteralPath $dll)) {
        try {
            New-Item -ItemType Directory -Force $cache | Out-Null
            Get-ChildItem -LiteralPath $cache -Filter "$nom-*.dll" | Remove-Item -Force -ErrorAction SilentlyContinue   # anciennes versions
            $p = @{ TypeDefinition = $code; OutputAssembly = $dll; OutputType = 'Library' }; if ($refs) { $p.ReferencedAssemblies = $refs }
            Add-Type @p
        } catch {   # cache impossible (disque, droits) : compile en memoire comme avant
            $p = @{ TypeDefinition = $code }; if ($refs) { $p.ReferencedAssemblies = $refs }
            Add-Type @p; return
        }
    }
    [void][Reflection.Assembly]::LoadFrom($dll)
}

Import-CSharp 'LanceurBarre' -refs 'System.Windows.Forms', 'System.Drawing', 'System' -code @'
using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using System.Windows.Forms;
// Fenetre de suggestions qui s'affiche SANS prendre le clavier (sinon on ne peut plus taper)
public class LanceurPopup : Form {
    protected override bool ShowWithoutActivation { get { return true; } }
    protected override CreateParams CreateParams {
        get { var cp = base.CreateParams; cp.ExStyle |= 0x08000000 | 0x00000080 | 0x00000008; return cp; } // NOACTIVATE | TOOLWINDOW | TOPMOST
    }
    // Un clic sur une suggestion ne doit pas activer cette fenetre : sinon la barre recoit Deactivate
    // (qui la vide et cache la liste) avant que le clic n'arrive.
    protected override void WndProc(ref Message m) {
        if (m.Msg == 0x0021) { m.Result = new IntPtr(3); return; }   // WM_MOUSEACTIVATE -> MA_NOACTIVATE
        base.WndProc(ref m);
    }
}
public class LanceurNative : NativeWindow {
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] static extern bool RegisterHotKey(IntPtr h, int id, uint mod, uint vk);
    [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
    [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr h);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr SendMessage(IntPtr h, int msg, IntPtr w, string l);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr FindWindow(string c, string t);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr FindWindowEx(IntPtr p, IntPtr after, string c, string t);
    [StructLayout(LayoutKind.Sequential)] struct RECT { public int L, T, R, B; }
    [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr h, out RECT r);
    public event EventHandler HotKey;
    public LanceurNative() { CreateHandle(new CreateParams()); }
    public bool Register(uint mod, uint vk) { return RegisterHotKey(Handle, 1, mod, vk); }
    protected override void WndProc(ref Message m) {
        if ((m.Msg == 0x0312 || m.Msg == 0x8001) && HotKey != null) HotKey(this, EventArgs.Empty);   // WM_HOTKEY, ou touche Windows (WM_APP+1)
        base.WndProc(ref m);
    }
    // ---- Touche Windows seule : ouvre la barre au lieu du menu Demarrer ----
    // Crochet clavier bas niveau sur son propre thread (la frappe ne rame jamais, meme si la barre est occupee).
    // Win+E, Win+D... marchent toujours : on ne reagit que si la touche Windows est relachee sans autre touche entre-temps.
    delegate IntPtr LLProc(int n, IntPtr w, IntPtr l);
    [StructLayout(LayoutKind.Sequential)] struct KBD { public uint vk, scan, flags, time; public UIntPtr extra; }
    [StructLayout(LayoutKind.Sequential)] struct MSG { public IntPtr h; public uint msg; public IntPtr w, l; public uint time; public int x, y; }
    [DllImport("user32.dll")] static extern IntPtr SetWindowsHookEx(int id, LLProc fn, IntPtr mod, uint tid);
    [DllImport("user32.dll")] static extern IntPtr CallNextHookEx(IntPtr h, int n, IntPtr w, IntPtr l);
    [DllImport("user32.dll")] static extern int GetMessage(out MSG m, IntPtr h, uint a, uint b);
    [DllImport("user32.dll")] static extern bool PostMessage(IntPtr h, int msg, IntPtr w, IntPtr l);
    [DllImport("user32.dll")] static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extra);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern IntPtr GetModuleHandle(string n);
    LLProc proc; IntPtr hook, target; bool winDown, other;
    public void StartWinKey() {
        target = Handle; proc = HookProc;
        var t = new System.Threading.Thread(() => {
            hook = SetWindowsHookEx(13, proc, GetModuleHandle(null), 0);   // WH_KEYBOARD_LL
            MSG m; while (GetMessage(out m, IntPtr.Zero, 0, 0) > 0) { }
        });
        t.IsBackground = true; t.Start();
    }
    IntPtr HookProc(int n, IntPtr w, IntPtr l) {
        if (n >= 0) {
            var k = (KBD)Marshal.PtrToStructure(l, typeof(KBD));
            if ((k.flags & 0x10) == 0) {   // on ignore les touches simulees (les notres)
                int msg = w.ToInt32();
                bool down = msg == 0x100 || msg == 0x104, up = msg == 0x101 || msg == 0x105;
                if (k.vk == 0x5B || k.vk == 0x5C) {   // touche Windows gauche / droite
                    if (down) { if (!winDown) { winDown = true; other = false; } }
                    else if (up && winDown) {
                        winDown = false;
                        if (!other) {
                            // Une touche "muette" entre l'appui et le relachement : Windows n'ouvre pas le menu Demarrer
                            keybd_event(0xE8, 0, 0, UIntPtr.Zero); keybd_event(0xE8, 0, 2, UIntPtr.Zero);
                            keybd_event((byte)k.vk, 0, 1 | 2, UIntPtr.Zero);   // relachement de la touche Windows (simule)
                            PostMessage(target, 0x8001, IntPtr.Zero, IntPtr.Zero);
                            return new IntPtr(1);   // le vrai relachement est avale
                        }
                    }
                } else if (down && winDown) other = true;
            }
        }
        return CallNextHookEx(hook, n, w, l);
    }
    public static void KeepOnTop(IntPtr h) { SetWindowPos(h, new IntPtr(-1), 0, 0, 0, 0, 0x0001 | 0x0002 | 0x0010); }
    // Met la fenetre au premier plan, meme quand une autre appli a le clavier
    [DllImport("user32.dll")] static extern bool AttachThreadInput(uint a, uint b, bool f);
    [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();
    public static void Front(IntPtr h) {
        uint pid, ft = GetWindowThreadProcessId(GetForegroundWindow(), out pid), me = GetCurrentThreadId();
        if (ft != 0 && ft != me) { AttachThreadInput(me, ft, true); SetForegroundWindow(h); AttachThreadInput(me, ft, false); }
        else SetForegroundWindow(h);
    }
    // Derniere fenetre utilisee hors de la barre (pour lui rendre le clavier sur Echap)
    [DllImport("user32.dll")] static extern bool IsWindow(IntPtr h);
    public static IntPtr OtherForeground() {
        IntPtr f = GetForegroundWindow(); uint pid; GetWindowThreadProcessId(f, out pid);
        return (f == IntPtr.Zero || pid == (uint)System.Diagnostics.Process.GetCurrentProcess().Id) ? IntPtr.Zero : f;
    }
    public static bool Alive(IntPtr h) { return h != IntPtr.Zero && IsWindow(h); }
    public static void Placeholder(IntPtr box, string text) { SendMessage(box, 0x1501, new IntPtr(1), text); }
    // Rectangle de la barre des taches (vide si introuvable)
    public static Rectangle Taskbar() {
        IntPtr t = FindWindow("Shell_TrayWnd", null); RECT r;
        if (t == IntPtr.Zero || !GetWindowRect(t, out r)) return Rectangle.Empty;
        return Rectangle.FromLTRB(r.L, r.T, r.R, r.B);
    }
    // Rattache la fenetre a la barre des taches : une fenetre "possedee" reste toujours au-dessus de son proprietaire,
    // meme quand le menu Demarrer remet la barre des taches au premier plan.
    [DllImport("user32.dll", EntryPoint = "SetWindowLongPtrW")] static extern IntPtr SetWindowLongPtr(IntPtr h, int i, IntPtr v);
    [DllImport("user32.dll", EntryPoint = "GetWindowLongPtrW")] static extern IntPtr GetWindowLongPtr(IntPtr h, int i);
    public static void AttachToTaskbar(IntPtr h) {
        IntPtr t = FindWindow("Shell_TrayWnd", null);
        if (t != IntPtr.Zero && GetWindowLongPtr(h, -8) != t) SetWindowLongPtr(h, -8, t);   // GWLP_HWNDPARENT
    }
    // Une fenetre (film, jeu, diaporama...) est-elle en plein ecran sur l'ecran principal ?
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr h, System.Text.StringBuilder s, int n);
    [DllImport("user32.dll")] static extern IntPtr MonitorFromWindow(IntPtr h, uint f);
    [StructLayout(LayoutKind.Sequential)] struct MONITORINFO { public int cbSize; public RECT rcMonitor, rcWork; public uint dwFlags; }
    [DllImport("user32.dll")] static extern bool GetMonitorInfo(IntPtr m, ref MONITORINFO mi);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    public static bool FullscreenApp() {
        IntPtr f = GetForegroundWindow(); if (f == IntPtr.Zero) return false;
        uint pid; GetWindowThreadProcessId(f, out pid);
        if (pid == (uint)System.Diagnostics.Process.GetCurrentProcess().Id) return false;
        var cls = new System.Text.StringBuilder(64); GetClassName(f, cls, 64);
        string c = cls.ToString();
        if (c == "Progman" || c == "WorkerW" || c == "Shell_TrayWnd" || c == "Shell_SecondaryTrayWnd" || c == "Windows.UI.Core.CoreWindow") return false;
        RECT r; if (!GetWindowRect(f, out r)) return false;
        var mi = new MONITORINFO(); mi.cbSize = Marshal.SizeOf(typeof(MONITORINFO));
        if (!GetMonitorInfo(MonitorFromWindow(f, 2), ref mi) || (mi.dwFlags & 1) == 0) return false;   // ecran principal seulement
        return r.L <= mi.rcMonitor.L && r.T <= mi.rcMonitor.T && r.R >= mi.rcMonitor.R && r.B >= mi.rcMonitor.B;
    }
    [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr h, int cmd);
    public static void Hide(IntPtr h) { ShowWindow(h, 0); }
    public static void ShowNoActivate(IntPtr h) { ShowWindow(h, 4); }
    // Affiche / cache le bouton Demarrer de la barre des taches (le menu Demarrer s'ouvre toujours avec Ctrl+Echap).
    // L'Explorateur peut le remontrer (barre des taches reconstruite, Explorateur redemarre) : la minuterie de la barre le refait.
    // reserve : pixels laisses libres au bord gauche de la barre des taches (la barre elle-meme quand elle est a gauche), sinon 0.
    // Ne marche qu'avec une barre des taches classique (fenetres "Start" et "ReBarWindow32", ex. ExplorerPatcher) ; sinon ne fait rien.
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
    // L'Explorateur remet la zone des applis a cote du bouton (cache) a chaque reorganisation de la barre des taches
    // (icones cachees ouvertes, appli lancee...). La minuterie de 500 ms laisserait les applis sous la barre un instant :
    // un crochet WinEvent surveille la zone des applis et la replace des qu'elle bouge.
    delegate void WinEventProc(IntPtr hook, uint ev, IntPtr hwnd, int idObject, int idChild, uint thread, uint time);
    [DllImport("user32.dll")] static extern IntPtr SetWinEventHook(uint min, uint max, IntPtr mod, WinEventProc proc, uint pid, uint tid, uint flags);
    [DllImport("user32.dll")] static extern bool UnhookWinEvent(IntPtr h);
    static WinEventProc moveProc;   // garde une reference, sinon le ramasse-miettes le libere
    static IntPtr moveHook, moveRebar;
    static bool lastVisible = true; static int lastReserve;
    static void OnMove(IntPtr hook, uint ev, IntPtr hwnd, int idObject, int idChild, uint thread, uint time) {
        if (hwnd == moveRebar && idObject == 0 && !lastVisible) StartButton(false, lastReserve);
    }
    static void WatchRebar(IntPtr rebar) {
        if (rebar == moveRebar && moveHook != IntPtr.Zero) return;
        if (moveHook != IntPtr.Zero) { UnhookWinEvent(moveHook); moveHook = IntPtr.Zero; }
        moveRebar = rebar; if (rebar == IntPtr.Zero) return;
        uint pid; GetWindowThreadProcessId(rebar, out pid);
        if (moveProc == null) moveProc = OnMove;
        moveHook = SetWinEventHook(0x800B, 0x800B, IntPtr.Zero, moveProc, pid, 0, 0);   // EVENT_OBJECT_LOCATIONCHANGE, hors contexte
    }
    // Changement de fenetre au premier plan (et fenetre agrandie/restauree) : la barre se recale tout de suite,
    // ce qui permet une minuterie de secours lente au lieu d'un reveil toutes les 500 ms
    static WinEventProc fgProc; static IntPtr fgHook, fgHook2;
    public static Action Changement;
    static void OnFg(IntPtr hook, uint ev, IntPtr hwnd, int idObject, int idChild, uint thread, uint time) {
        if (idObject != 0) return; var a = Changement; if (a != null) a();
    }
    public static void SurveillerPremierPlan() {
        if (fgHook != IntPtr.Zero) return;
        fgProc = OnFg;
        fgHook = SetWinEventHook(0x0003, 0x0003, IntPtr.Zero, fgProc, 0, 0, 0);    // EVENT_SYSTEM_FOREGROUND
        fgHook2 = SetWinEventHook(0x0016, 0x0017, IntPtr.Zero, fgProc, 0, 0, 0);   // EVENT_SYSTEM_MINIMIZESTART/END
    }
    public static bool StartButton(bool visible, int reserve) {
        lastVisible = visible; lastReserve = reserve;
        IntPtr t = FindWindow("Shell_TrayWnd", null); if (t == IntPtr.Zero) return false;
        IntPtr s = FindWindowEx(t, IntPtr.Zero, "Start", null); if (s == IntPtr.Zero) return false;
        if (IsWindowVisible(s) != visible) ShowWindow(s, visible ? 5 : 0);   // SW_SHOW / SW_HIDE
        // Glisse la zone des applis (epinglees / ouvertes) a la place du bouton (ou apres la barre), ou la remet a cote du bouton.
        RECT tr, sr, br;
        IntPtr b = FindWindowEx(t, IntPtr.Zero, "ReBarWindow32", null);
        WatchRebar(visible ? IntPtr.Zero : b);
        if (b == IntPtr.Zero || !GetWindowRect(t, out tr) || !GetWindowRect(s, out sr) || !GetWindowRect(b, out br)) return true;
        if (tr.R - tr.L < tr.B - tr.T) return true;   // barre des taches verticale : on ne touche pas
        int left = visible ? sr.R : (reserve > 0 ? tr.L + reserve : sr.L);
        if (br.L != left && br.R > left)
            SetWindowPos(b, IntPtr.Zero, left - tr.L, br.T - tr.T, br.R - left, br.B - br.T, 0x0004 | 0x0010);   // NOZORDER | NOACTIVATE
        return true;
    }
    // Bord gauche de la zone horloge / icones systeme (0 si introuvable)
    public static int TrayLeft() {
        IntPtr t = FindWindow("Shell_TrayWnd", null); if (t == IntPtr.Zero) return 0;
        IntPtr n = FindWindowEx(t, IntPtr.Zero, "TrayNotifyWnd", null); RECT r;
        if (n == IntPtr.Zero || !GetWindowRect(n, out r)) return 0;
        return r.L;
    }
}
// Icone d'une appli (appli du menu Demarrer, fichier ou dossier), avec transparence
[ComImport, Guid("bcc18b79-ba16-442f-80c4-8a59c30c463b"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IShellItemImageFactory { [PreserveSig] int GetImage(SIZE size, int flags, out IntPtr phbm); }
[StructLayout(LayoutKind.Sequential)] struct SIZE { public int cx, cy; }
public static class LanceurIcon {
    [DllImport("shell32.dll", CharSet = CharSet.Unicode, PreserveSig = false)]
    static extern void SHCreateItemFromParsingName(string path, IntPtr pbc, [MarshalAs(UnmanagedType.LPStruct)] Guid riid, [MarshalAs(UnmanagedType.Interface)] out IShellItemImageFactory ppv);
    [DllImport("gdi32.dll")] static extern bool DeleteObject(IntPtr h);
    public static Bitmap Get(string path, int size) {
        IntPtr hb = IntPtr.Zero;
        try {
            IShellItemImageFactory f;
            SHCreateItemFromParsingName(path, IntPtr.Zero, typeof(IShellItemImageFactory).GUID, out f);
            if (f.GetImage(new SIZE { cx = size, cy = size }, 0x4, out hb) != 0) return null;   // SIIGBF_ICONONLY
            using (var src = Image.FromHbitmap(hb)) {
                if (Image.GetPixelFormatSize(src.PixelFormat) < 32) return new Bitmap(src);
                var d = src.LockBits(new Rectangle(0, 0, src.Width, src.Height), ImageLockMode.ReadOnly, src.PixelFormat);
                try { using (var argb = new Bitmap(d.Width, d.Height, d.Stride, PixelFormat.Format32bppArgb, d.Scan0)) return new Bitmap(argb); }
                finally { src.UnlockBits(d); }
            }
        } catch { return null; }
        finally { if (hb != IntPtr.Zero) DeleteObject(hb); }
    }
    // Raccourcis du menu Demarrer crees par un installeur MSI dont l'icone est un .ico range dans C:\Windows\Installer :
    // Windows leur donne l'icone generique d'image, la barre lit donc le .ico elle-meme.
    // Nom du raccourci -> chemin du .ico (trouve dans les octets du .lnk, en UTF-16, a n'importe quel decalage).
    static readonly System.Text.RegularExpressions.Regex icoMsi = new System.Text.RegularExpressions.Regex(
        @"\\Installer\\(\{[0-9A-F-]+\}\\[^\x00\\/:*?""<>|]+\.ico)", System.Text.RegularExpressions.RegexOptions.IgnoreCase);
    public static System.Collections.Generic.Dictionary<string, string> IconesMsi(string[] dirs) {
        var res = new System.Collections.Generic.Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        string installer = System.IO.Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "Installer");
        foreach (var dir in dirs) {
            if (!System.IO.Directory.Exists(dir)) continue;
            foreach (var f in System.IO.Directory.GetFiles(dir, "*.lnk", System.IO.SearchOption.AllDirectories)) {
                try {
                    var b = System.IO.File.ReadAllBytes(f);
                    var m = icoMsi.Match(System.Text.Encoding.Unicode.GetString(b));
                    if (!m.Success && b.Length > 1) m = icoMsi.Match(System.Text.Encoding.Unicode.GetString(b, 1, b.Length - 1));
                    if (!m.Success) continue;
                    var ico = System.IO.Path.Combine(installer, m.Groups[1].Value);
                    if (System.IO.File.Exists(ico)) res[System.IO.Path.GetFileNameWithoutExtension(f)] = ico;
                } catch { }
            }
        }
        return res;
    }
    // Icone numero index d'un fichier .dll / .exe (actions integrees : "shell32.dll,27")
    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    static extern int SHDefExtractIcon(string path, int index, uint flags, out IntPtr large, out IntPtr small, uint size);
    [DllImport("user32.dll")] static extern bool DestroyIcon(IntPtr h);
    public static Bitmap FromResource(string path, int index, int size) {
        IntPtr large, small;
        if (SHDefExtractIcon(path, index, 0, out large, out small, (uint)size) != 0 || large == IntPtr.Zero) return null;
        try { using (var ico = Icon.FromHandle(large)) return ico.ToBitmap(); }
        finally { DestroyIcon(large); }
    }
    // Une image utilisee comme icone (Steam garde celles des jeux en petits jpg) : reduite a la bonne taille
    public static Bitmap FromPicture(string path, int size) {
        try {
            using (var src = new Bitmap(new System.IO.MemoryStream(System.IO.File.ReadAllBytes(path)))) {
                var img = new Bitmap(size, size);
                using (var g = Graphics.FromImage(img)) { g.InterpolationMode = System.Drawing.Drawing2D.InterpolationMode.HighQualityBicubic; g.DrawImage(src, 0, 0, size, size); }
                return img;
            }
        } catch { return null; }
    }
}
// Menus clic droit sombres (memes couleurs que la barre)
public class LanceurMenuCouleurs : ProfessionalColorTable {
    static readonly Color Bg = Color.FromArgb(43, 43, 43), Hover = Color.FromArgb(62, 62, 62), Line = Color.FromArgb(70, 70, 70);
    public override Color ToolStripDropDownBackground { get { return Bg; } }
    public override Color ImageMarginGradientBegin { get { return Bg; } }
    public override Color ImageMarginGradientMiddle { get { return Bg; } }
    public override Color ImageMarginGradientEnd { get { return Bg; } }
    public override Color MenuBorder { get { return Line; } }
    public override Color MenuItemBorder { get { return Hover; } }
    public override Color MenuItemSelected { get { return Hover; } }
    public override Color MenuItemSelectedGradientBegin { get { return Hover; } }
    public override Color MenuItemSelectedGradientEnd { get { return Hover; } }
    public override Color MenuItemPressedGradientBegin { get { return Hover; } }
    public override Color MenuItemPressedGradientEnd { get { return Hover; } }
    public override Color CheckBackground { get { return Bg; } }
    public override Color CheckSelectedBackground { get { return Hover; } }
    public override Color CheckPressedBackground { get { return Hover; } }
    public override Color SeparatorDark { get { return Line; } }
    public override Color SeparatorLight { get { return Bg; } }
}
public class LanceurMenuSombre : ToolStripProfessionalRenderer {
    static readonly Color Text = Color.FromArgb(235, 235, 235), Hover = Color.FromArgb(62, 62, 62);
    public LanceurMenuSombre() : base(new LanceurMenuCouleurs()) { RoundedEdges = false; }
    protected override void OnRenderMenuItemBackground(ToolStripItemRenderEventArgs e) {
        if (!e.Item.Selected || !e.Item.Enabled) return;
        using (var b = new SolidBrush(Hover)) e.Graphics.FillRectangle(b, 3, 0, e.Item.Width - 6, e.Item.Height);
    }
    protected override void OnRenderItemText(ToolStripItemTextRenderEventArgs e) {
        var r = new Rectangle(e.TextRectangle.X, 0, e.TextRectangle.Width, e.Item.Height);
        TextRenderer.DrawText(e.Graphics, e.Text, e.TextFont, r, e.Item.Enabled ? Text : Color.Gray,
            TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
    }
    protected override void OnRenderItemCheck(ToolStripItemImageRenderEventArgs e) {
        var r = e.ImageRectangle; var g = e.Graphics;
        g.SmoothingMode = System.Drawing.Drawing2D.SmoothingMode.AntiAlias;
        using (var p = new Pen(Text, Math.Max(1.5f, r.Height / 9f)))
            g.DrawLines(p, new[] { new PointF(r.Left + r.Width * 0.22f, r.Top + r.Height * 0.52f),
                                   new PointF(r.Left + r.Width * 0.42f, r.Top + r.Height * 0.72f),
                                   new PointF(r.Left + r.Width * 0.78f, r.Top + r.Height * 0.30f) });
    }
}
'@
[void][LanceurNative]::SetProcessDPIAware()
[System.Windows.Forms.Application]::EnableVisualStyles()

# Journal (demarrage, arret, lancements, erreurs) dans %APPDATA%\Lanceur\barre.log
$journal = Join-Path $env:APPDATA 'Lanceur\barre.log'
New-Item -ItemType Directory -Force (Split-Path $journal) | Out-Null
function Write-Journal([string]$m) {
    try {
        if ((Test-Path $journal) -and (Get-Item $journal).Length -gt 200KB) { Remove-Item $journal -Force }
        Add-Content -Path $journal -Value ("{0:yyyy-MM-dd HH:mm:ss}  {1}" -f (Get-Date), $m) -Encoding UTF8
    } catch {}
}
Write-Journal "Demarrage (PID $PID)"
# Une erreur dans la barre ne doit jamais la fermer : on la note et on continue
[Windows.Forms.Application]::SetUnhandledExceptionMode('CatchException')
[Windows.Forms.Application]::add_ThreadException({ param($s, $e) Write-Journal "Erreur : $($e.Exception.Message)" })

$importDiffere = $true   # la liste des applis se charge une fois la barre a l'ecran (voir la fin du fichier)
. (Join-Path $PSScriptRoot 'LanceurCore.ps1')

# Caches disque : la liste des applis et les icones deja extraites (demarrage instantane)
$cacheDossier = Join-Path $env:APPDATA 'Lanceur\cache'
$cacheListe = Join-Path $cacheDossier 'apps.xml'
$cacheIcones = Join-Path $cacheDossier 'icones'
[void](New-Item -ItemType Directory -Force -Path $cacheIcones -ErrorAction SilentlyContinue)

$g = [Drawing.Graphics]::FromHwnd([IntPtr]::Zero); $scale = $g.DpiX / 96; $g.Dispose()

# Cote de la barre des taches ou se place la barre (menu clic droit), memorise dans %APPDATA%\Lanceur\reglages.json.
# Haut / bas suit toujours la barre des taches.   Droite : a cote de l'horloge (defaut)   Gauche : a la place du bouton Demarrer
$reglagesFile = Join-Path $env:APPDATA 'Lanceur\reglages.json'
$script:cote = 'Droite'
try { if ((Get-Content $reglagesFile -Raw -ErrorAction Stop | ConvertFrom-Json).Cote -eq 'Gauche') { $script:cote = 'Gauche' } } catch {}
function Set-Cote([string]$c) {
    $script:cote = $c
    try { @{ Cote = $c } | ConvertTo-Json | Set-Content -Encoding UTF8 $reglagesFile } catch {}
    Write-Journal "Position : $c"
    Update-Layout; Update-BoutonDemarrer
}

# Bouton Demarrer : cache quand la barre prend sa place (gauche) ou si $MasquerDemarrer est active.
# Les applis epinglees / ouvertes glissent alors a gauche : a la place du bouton, ou juste apres la barre.
$script:demarrerCache = $false
function Update-BoutonDemarrer {
    if ($script:cote -eq 'Gauche') {
        $script:demarrerCache = [LanceurNative]::StartButton($false, $bar.Right - $script:tbLeft + [int](6 * $scale))
    } elseif ($MasquerDemarrer) {
        $script:demarrerCache = [LanceurNative]::StartButton($false, 0)
    } elseif ($script:demarrerCache) {
        [void][LanceurNative]::StartButton($true, 0); $script:demarrerCache = $false
    }
}
$bg     = [Drawing.Color]::FromArgb(45, 45, 45)
$bgPop  = [Drawing.Color]::FromArgb(32, 32, 32)
$selCol = [Drawing.Color]::FromArgb(60, 90, 140)
$brBg   = New-Object Drawing.SolidBrush($bgPop)
$brSel  = New-Object Drawing.SolidBrush($selCol)

# ---- Icones (avec cache) ----
$script:icons = @{}
$script:iconParChemin = @{}
$iconPx = [int](32 * $scale)
# ---- Icones des sites (alias vers une URL) ----
# L'icone du site est telechargee une fois, directement depuis le site (favicon.ico, sinon apple-touch-icon.png),
# en arriere-plan, puis gardee dans %APPDATA%\Lanceur\favicons. En attendant : l'icone du navigateur.
$faviconsDir = Join-Path $env:APPDATA 'Lanceur\favicons'
New-Item -ItemType Directory -Force $faviconsDir | Out-Null
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
$script:faviconTaches = @{}   # site -> @{ Tache; Client; Essai }
$script:faviconEchecs = @{}   # sites sans icone recuperable (on ne reessaie pas avant le prochain demarrage)
# Essais dans l'ordre :
#   dossier : favicon.ico dans le dossier de la page (outlook.live.com/mail/favicon.ico : la racine refuse)
#   /favicon.ico, /apple-touch-icon.png : a la racine du site
#   page, accueil : lit la page visee, puis la page d'accueil, pour trouver l'icone declaree (<link rel="icon" href=...>)
#   parent : en dernier, favicon.ico du domaine principal (app.proxy-cheap.com bloque, proxy-cheap.com repond)
$faviconEssais = @('dossier', '/favicon.ico', '/apple-touch-icon.png', 'page', 'accueil', 'parent')
$script:faviconUrl = @{}   # site -> adresse complete visee par l'alias
[Net.ServicePointManager]::Expect100Continue = $false

# Adresse visee par une entree : sa cible est une URL, ou un programme suivi d'une URL ("brave.exe" https://...)
function Get-SiteUrl($a) {
    if (-not $a.Target -or $a.Type -eq 'Parametres') { return $null }
    $prog, $arg = Split-Commande $a.Target
    $u = if ($prog -match '^https?://') { $prog } elseif ($arg -match '^(https?://\S+)') { $Matches[1] } else { return $null }
    try { [uri]$u } catch { $null }
}
function Get-SiteHote($a) { $u = Get-SiteUrl $a; if ($u) { $u.Host } }
# Ton icone a toi d'abord (raccourcis\.icons\acck.io.png, ou sans "www." : youtube.com.png), puis celle telechargee
function Get-FaviconFichier([string]$hote) {
    $perso = Join-Path $raccourcisDir '.icons'
    foreach ($dir in $perso, $faviconsDir) {
        foreach ($nom in $hote, ($hote -replace '^www\.', '')) {
            foreach ($ext in 'png', 'ico') { $f = Join-Path $dir "$nom.$ext"; if (Test-Path -LiteralPath $f) { return $f } }
        }
    }
    $null
}
function Read-Favicon([string]$f) {
    try {
        if ($f.EndsWith('.ico')) { $ico = New-Object Drawing.Icon($f, $iconPx, $iconPx); return $ico.ToBitmap() }
        [LanceurIcon]::FromPicture($f, $iconPx)
    } catch { $null }
}
function Start-Favicon([string]$hote, [int]$essai = 0) {
    if ($essai -ge $faviconEssais.Count) { $script:faviconEchecs[$hote] = $true; $script:faviconTaches.Remove($hote); return }
    $e = $faviconEssais[$essai]
    $u = $script:faviconUrl[$hote]; if (-not $u) { $u = [uri]"https://$hote/" }
    switch ($e) {
        'dossier' {
            $dossier = $u.AbsolutePath.Substring(0, $u.AbsolutePath.LastIndexOf('/') + 1)
            if ($dossier -eq '/') { Start-Favicon $hote ($essai + 1) }   # deja la racine : essai suivant
            else { Start-FaviconTelechargement $hote "https://$hote$($dossier)favicon.ico" $essai $false }
        }
        'parent'  {
            $parts = $hote -split '\.'
            if ($parts.Count -gt 2) { Start-FaviconTelechargement $hote "https://$(($parts[-2..-1]) -join '.')/favicon.ico" $essai $false }
            else { Start-Favicon $hote ($essai + 1) }
        }
        'page'    { Start-FaviconTelechargement $hote ([string]$u) $essai $true }
        'accueil' { if ($u.AbsolutePath -eq '/') { Start-Favicon $hote ($essai + 1) } else { Start-FaviconTelechargement $hote "https://$hote/" $essai $true } }
        default   { Start-FaviconTelechargement $hote "https://$hote$e" $essai $false }
    }
}
# $page : on telecharge la page (texte) pour y lire l'adresse de l'icone, pas l'icone elle-meme
function Start-FaviconTelechargement([string]$hote, [string]$url, [int]$essai, [bool]$page) {
    $wc = New-Object Net.WebClient
    $wc.Headers['User-Agent'] = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) Lanceur'; $wc.Encoding = [Text.Encoding]::UTF8
    $tache = if ($page) { $wc.DownloadStringTaskAsync($url) } else { $wc.DownloadDataTaskAsync($url) }
    $script:faviconTaches[$hote] = @{ Tache = $tache; Client = $wc; Essai = $essai; Page = $page; Url = $url }
    $faviconMinuterie.Start()
}
# Verifie les telechargements en cours (sur le fil de l'interface : rien a synchroniser)
$faviconMinuterie = New-Object Windows.Forms.Timer
$faviconMinuterie.Interval = 400
$faviconMinuterie.Add_Tick({
    foreach ($hote in @($script:faviconTaches.Keys)) {
        $t = $script:faviconTaches[$hote]
        if (-not $t.Tache.IsCompleted) { continue }
        $resultat = if ($t.Tache.Status -eq 'RanToCompletion') { $t.Tache.Result } else { $null }
        $t.Client.Dispose()
        if ($t.Page) {
            # Page d'accueil : adresse de l'icone declaree (<link rel="icon" href=...>), puis on la telecharge
            $href = $null
            if ($resultat) {
                foreach ($m in [regex]::Matches($resultat, '<link[^>]+>')) {
                    if ($m.Value -match 'rel\s*=\s*"?[^">]*icon' -and $m.Value -match 'href\s*=\s*"([^"]+)"') { $href = [Net.WebUtility]::HtmlDecode($Matches[1]); break }
                }
            }
            if ($href) { try { Start-FaviconTelechargement $hote ([string](New-Object Uri((New-Object Uri $t.Url), $href))) $t.Essai $false; continue } catch {} }
            Start-Favicon $hote ($t.Essai + 1); continue
        }
        $octets = $resultat
        $ok = $false
        if ($octets -and $octets.Length -gt 60) {
            $png = $octets[0] -eq 0x89 -and $octets[1] -eq 0x50
            $f = Join-Path $faviconsDir "$hote.$(if ($png) { 'png' } else { 'ico' })"
            [IO.File]::WriteAllBytes($f, $octets)
            if (Read-Favicon $f) { $ok = $true } else { Remove-Item -LiteralPath $f -ErrorAction SilentlyContinue }
        }
        if ($ok) {
            $script:faviconTaches.Remove($hote)
            # les entrees de ce site reprennent leur icone au prochain dessin
            foreach ($a in $script:apps) { if ($a.Target -and (Get-SiteHote $a) -eq $hote) { $script:icons.Remove($a.Id) } }
            $list.Invalidate(); Update-BarIcon
            Write-Journal "Icone du site recuperee : $hote"
        } else { Start-Favicon $hote ($t.Essai + 1) }
    }
    if (-not $script:faviconTaches.Count) { $faviconMinuterie.Stop() }
})

function Get-AppIcon($a) {
    if (-not $a) { return $null }
    if ($script:icons.ContainsKey($a.Id)) { return $script:icons[$a.Id] }
    $hote = Get-SiteHote $a
    if ($hote) {
        $f = Get-FaviconFichier $hote
        if ($f) { $img = Read-Favicon $f; if ($img) { $script:icons[$a.Id] = $img; return $img } }
        elseif (-not $script:faviconEchecs[$hote] -and -not $script:faviconTaches.ContainsKey($hote)) { $script:faviconUrl[$hote] = Get-SiteUrl $a; Start-Favicon $hote }
    }
    # Icone deja extraite lors d'un lancement precedent : lue sur le disque (~1 ms au lieu de ~25)
    $cf = Get-IconeCacheFichier $a
    if (Test-Path -LiteralPath $cf) {
        try { $img = [Drawing.Image]::FromStream((New-Object IO.MemoryStream(, [IO.File]::ReadAllBytes($cf)))); $script:icons[$a.Id] = $img; return $img } catch {}
    }
    $path = $null
    if ($a.IconPath) { $path = $a.IconPath }   # Panneau de configuration / Parametres
    elseif ($a.Target) {
        $t = [Environment]::ExpandEnvironmentVariables($a.Target)
        if (Test-Path -LiteralPath $t -ErrorAction SilentlyContinue) { $path = (Resolve-Path -LiteralPath $t).Path }
        else {
            $prog = (Split-Commande $t)[0]   # programme avec arguments ("brave.exe" https://...) : icone du programme
            if (Test-Path -LiteralPath $prog -ErrorAction SilentlyContinue) { $path = $prog }
            else { $cmd = Get-Command $prog -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1; if ($cmd) { $path = $cmd.Source } }
        }
    } else {
        # Appli installee par un MSI dont Windows montre une icone generique : on lit son vrai .ico
        if ($null -eq $script:msiIcones) { try { $script:msiIcones = [LanceurIcon]::IconesMsi([string[]]@([Environment]::GetFolderPath('CommonPrograms'), [Environment]::GetFolderPath('Programs'))) } catch { $script:msiIcones = @{} } }
        $path = if ($script:msiIcones.ContainsKey($a.Name)) { "$($script:msiIcones[$a.Name]),0" } else { "shell:AppsFolder\$($a.Id)" }
    }
    # Meme fichier d'icone pour beaucoup d'entrees (taches, pages Parametres) : extrait une seule fois
    if ($path -and $script:iconParChemin.ContainsKey($path)) { $img = $script:iconParChemin[$path] }
    else {
        $img = if (-not $path) { $null }
               elseif ($path -match '\.(jpg|png)$') { [LanceurIcon]::FromPicture($path, $iconPx) }                          # jeux Steam
               elseif ($path -match '^(.+\.(dll|exe|ico)),(-?\d+)$') { [LanceurIcon]::FromResource($Matches[1], [int]$Matches[3], $iconPx) }   # actions, applis MSI
               else { [LanceurIcon]::Get($path, $iconPx) }
        if ($path) { $script:iconParChemin[$path] = $img }
    }
    $script:icons[$a.Id] = $img
    if ($img) { try { $img.Save($cf, [Drawing.Imaging.ImageFormat]::Png) } catch {} }
    $img
}
function Get-IconeCacheFichier($a) {
    $sha = [Security.Cryptography.SHA1]::Create()
    $h = -join ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes("$($a.Id)|$($a.Target)|$($a.IconPath)|$iconPx"))[0..9] | ForEach-Object { '{0:x2}' -f $_ })
    Join-Path $cacheIcones "$h.png"
}
function Clear-IconesCache { Get-ChildItem -LiteralPath $cacheIcones -Filter *.png -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue }

# Une icone coute ~25 ms la premiere fois : on les precharge toutes en fond (les plus utilisees d'abord),
# deux par tick et jamais pendant la frappe, pour que les suggestions s'affichent toujours instantanement.
$script:fileIcones = New-Object Collections.Queue
$prechargement = New-Object Windows.Forms.Timer
$prechargement.Interval = 20
$prechargement.Add_Tick({
    if ($box.Focused -and $box.Text) { return }
    for ($n = 0; $n -lt 2 -and $script:fileIcones.Count; $n++) { [void](Get-AppIcon $script:fileIcones.Dequeue()) }
    if (-not $script:fileIcones.Count) { $prechargement.Stop() }
})
function Start-PrechargementIcones {
    $script:fileIcones.Clear()
    foreach ($a in ($script:apps | Sort-Object { -[int]$script:hist[$_.Id] })) {
        if (-not $script:icons.ContainsKey($a.Id)) { $script:fileIcones.Enqueue($a) }
    }
    if ($script:fileIcones.Count) { $prechargement.Start() }
}

# Loupe dessinee une fois (icone de la barre quand rien n'est tape)
function New-Loupe([int]$s) {
    $b = New-Object Drawing.Bitmap($s, $s)
    $gr = [Drawing.Graphics]::FromImage($b); $gr.SmoothingMode = 'AntiAlias'
    $pen = New-Object Drawing.Pen([Drawing.Color]::FromArgb(200, 200, 200), [single]([Math]::Max(1.5, $s / 11)))
    $d = $s * 0.58; $o = $s * 0.08
    $gr.DrawEllipse($pen, [single]$o, [single]$o, [single]$d, [single]$d)
    $gr.DrawLine($pen, [single]($o + $d * 0.85), [single]($o + $d * 0.85), [single]($s * 0.92), [single]($s * 0.92))
    $gr.Dispose(); $b
}

# ---- La barre ----
$bar = New-Object Windows.Forms.Form
$bar.AutoScaleMode = 'None'
$bar.FormBorderStyle = 'None'
$bar.ShowInTaskbar = $false
$bar.StartPosition = 'Manual'
$bar.TopMost = $true
$bar.BackColor = $bg
$bar.MinimumSize = New-Object Drawing.Size(1, 1)
# Ni agrandie ni reduite (Windows+Haut l'agrandissait en plein ecran : elle ne laissait plus voir qu'un coin en haut)
$bar.MaximizeBox = $false; $bar.MinimizeBox = $false

$pic = New-Object Windows.Forms.PictureBox
$pic.SizeMode = 'Zoom'
$pic.BackColor = $bg
$bar.Controls.Add($pic)

$box = New-Object Windows.Forms.TextBox
$box.BorderStyle = 'None'
$box.BackColor = $bg
$box.ForeColor = [Drawing.Color]::White
$box.Font = New-Object Drawing.Font('Segoe UI', 10)
$bar.Controls.Add($box)

$script:loupe = $null
$script:lay = $null

# Place la barre dans la barre des taches, juste a gauche de l'horloge.
# Appele en continu : se recale si la barre des taches n'etait pas prete au demarrage, ou si l'ecran change.
function Update-Layout {
    # Hauteur/position verticale : ecran - zone de travail (stable). Gere la barre des taches en haut OU en bas.
    # La fenetre Shell_TrayWnd, elle, s'agrandit parfois (menu des icones cachees, animations) : dernier recours seulement.
    $scr = [Windows.Forms.Screen]::PrimaryScreen.Bounds
    $wa  = [Windows.Forms.Screen]::PrimaryScreen.WorkingArea
    $enHaut = $false
    if ($wa.Top -gt $scr.Top) { $enHaut = $true; $hgt = $wa.Top - $scr.Top }
    elseif ($wa.Bottom -lt $scr.Bottom) { $hgt = $scr.Bottom - $wa.Bottom }
    else {
        # barre des taches masquee automatiquement : on regarde ou est Shell_TrayWnd
        $t = [LanceurNative]::Taskbar()
        $enHaut = (-not $t.IsEmpty) -and ($t.Top -le $scr.Top + 2) -and ($t.Bottom -lt $scr.Bottom - 2)
        $hgt = if (-not $t.IsEmpty) { $t.Height } else { 0 }
    }
    if ($hgt -lt 20 -or $hgt -gt 120 * $scale) { $hgt = [int](48 * $scale) }   # pas encore prete
    $tbY = if ($enHaut) { $scr.Top } else { $scr.Bottom - $hgt }
    $tb = New-Object Drawing.Rectangle($scr.Left, $tbY, $scr.Width, $hgt)
    $script:tbEnHaut = $enHaut; $script:tbBottom = $tb.Bottom
    $w = [int]($Largeur * $scale)
    $h = [int]([Math]::Min($tb.Height * 0.66, 36 * $scale))
    $script:tbLeft = $tb.Left
    if ($script:cote -eq 'Gauche') {
        $x = $tb.Left + [int](6 * $scale)   # a la place du bouton Demarrer
    } else {
        $right = [LanceurNative]::TrayLeft()
        if ($right -le $tb.Left + $w -or $right -gt $tb.Right) { $right = $tb.Right - [int]($MargeDroite * $scale) }
        $x = $right - $w - [int](8 * $scale)
    }
    $y = $tb.Top + [int](($tb.Height - $h) / 2)
    $want = New-Object Drawing.Rectangle($x, $y, $w, $h)
    $key = "$x,$y,$w,$h,$($tb.Top)"
    if ($key -eq $script:lay) {
        # Windows deplace parfois la fenetre tout seul (vers la zone de travail) : on la remet a sa place
        if (-not $bar.Bounds.Equals($want)) { $bar.Bounds = $want; Write-Journal "Replacee (Windows l'avait deplacee)" }
        return
    }
    $script:lay = $key
    $script:tbTop = $tb.Top; $script:barX = $x
    $bar.Bounds = $want
    # coins arrondis
    $r = [int](8 * $scale); $p = New-Object Drawing.Drawing2D.GraphicsPath
    $p.AddArc(0, 0, $r * 2, $r * 2, 180, 90); $p.AddArc($w - $r * 2, 0, $r * 2, $r * 2, 270, 90)
    $p.AddArc($w - $r * 2, $h - $r * 2, $r * 2, $r * 2, 0, 90); $p.AddArc(0, $h - $r * 2, $r * 2, $r * 2, 90, 90)
    $p.CloseFigure(); $bar.Region = New-Object Drawing.Region($p)
    # icone a gauche, texte a droite
    $is = [int]($h * 0.58)
    $pic.Bounds = New-Object Drawing.Rectangle([int](8 * $scale), [int](($h - $is) / 2), $is, $is)
    $script:loupe = New-Loupe $is
    if (-not $box.Text) { $pic.Image = $script:loupe }
    $bx = $pic.Right + [int](6 * $scale)
    $box.Left = $bx
    $box.Width = $w - $bx - [int](8 * $scale)
    $box.Top = [int](($h - $box.Height) / 2)
}

$bar.Add_Load({ Update-Layout; [LanceurNative]::AttachToTaskbar($bar.Handle); [LanceurNative]::Placeholder($box.Handle, 'Rechercher...') })

# ---- Le menu de suggestions (au-dessus ou au-dessous de la barre) ----
$pop = New-Object LanceurPopup
$pop.AutoScaleMode = 'None'
$pop.FormBorderStyle = 'None'
$pop.ShowInTaskbar = $false
$pop.StartPosition = 'Manual'
$pop.BackColor = $bgPop
$pop.Padding = New-Object Windows.Forms.Padding([int](6 * $scale))
$popW = [int](380 * $scale)

$list = New-Object Windows.Forms.ListBox
$list.Dock = 'Fill'
$list.Font = New-Object Drawing.Font('Segoe UI', 11)
$list.BackColor = $bgPop
$list.ForeColor = [Drawing.Color]::Gainsboro
$list.BorderStyle = 'None'
$list.IntegralHeight = $false
$list.DrawMode = 'OwnerDrawFixed'
$list.ItemHeight = [int](34 * $scale)
$policeEtiquette = New-Object Drawing.Font('Segoe UI', 8)
$pop.Controls.Add($list)
$list.Add_HandleCreated({ [LanceurCue]::Sombre($list.Handle) })   # barre de defilement sombre (listes de jeux)

# Dessin d'une ligne : icone + nom (+ type a droite)
$list.Add_DrawItem({
    param($s, $e)
    if ($e.Index -lt 0 -or $e.Index -ge $script:results.Count) { return }
    $gr = $e.Graphics
    $sel = ($e.State -band [Windows.Forms.DrawItemState]::Selected) -ne 0
    $gr.FillRectangle($(if ($sel) { $brSel } else { $brBg }), $e.Bounds)
    $isz = [int](24 * $scale); $pad = [int](8 * $scale)
    $ico = Get-AppIcon $script:results[$e.Index]
    if ($ico) {
        $gr.InterpolationMode = 'HighQualityBicubic'
        $gr.DrawImage($ico, $e.Bounds.X + $pad, $e.Bounds.Y + [int](($e.Bounds.Height - $isz) / 2), $isz, $isz)
    }
    $tx = $e.Bounds.X + $pad * 2 + $isz
    $right = $e.Bounds.Right - $pad
    # Etiquette grise a droite pour tout ce qui n'est pas une appli ("Parametres", "Raccourci"...)
    $type = $script:results[$e.Index].Type
    if ($type -and $type -ne 'Appli') {
        $kw = [Windows.Forms.TextRenderer]::MeasureText($type, $policeEtiquette).Width
        $kr = New-Object Drawing.Rectangle(($right - $kw), $e.Bounds.Y, $kw, $e.Bounds.Height)
        $fl = [Windows.Forms.TextFormatFlags]'VerticalCenter, Right, SingleLine, NoPrefix'
        [Windows.Forms.TextRenderer]::DrawText($gr, $type, $policeEtiquette, $kr, $(if ($sel) { [Drawing.Color]::LightGray } else { [Drawing.Color]::Gray }), $fl)
        $right -= $kw + $pad
    }
    $rect = New-Object Drawing.Rectangle($tx, $e.Bounds.Y, ($right - $tx), $e.Bounds.Height)
    $col = if ($sel) { [Drawing.Color]::White } else { [Drawing.Color]::Gainsboro }
    $flags = [Windows.Forms.TextFormatFlags]'VerticalCenter, Left, SingleLine, EndEllipsis, NoPrefix'
    [Windows.Forms.TextRenderer]::DrawText($gr, [string]$list.Items[$e.Index], $list.Font, $rect, $col, $flags)
})

$script:results = @()
$script:aliasMode = $null
$fleche = [string][char]0x2192

function Update-BarIcon {
    $i = $list.SelectedIndex
    $img = if ($box.Text -and $i -ge 0 -and $i -lt $script:results.Count) { Get-AppIcon $script:results[$i] } else { $null }
    $pic.Image = if ($img) { $img } else { $script:loupe }
}
$list.Add_SelectedIndexChanged({ Update-BarIcon })

function Show-Results {
    # @(...) : garde un tableau meme avec un seul resultat
    # "ch=chrome" : mode creation d'alias
    if ($box.Text -match '^\s*([^=]+?)\s*=\s*(.*)$') {
        $script:aliasMode = $Matches[1]
        $script:results = @(Find-Apps $Matches[2] 10)
    } else {
        $script:aliasMode = $null
        $max = if ($box.Text -match '^\s*(steam|gog|s)\s') { 100 } else { 10 }   # "steam " / "s " / "gog " : toute la liste des jeux, qui defile
        $script:results = @(Find-Apps $box.Text $max)
    }
    $list.BeginUpdate(); $list.Items.Clear()
    foreach ($a in $script:results) {
        if ($script:aliasMode) { [void]$list.Items.Add("Alias  $($script:aliasMode)  $fleche  $($a.Name)") }
        else { [void]$list.Items.Add((Get-AppLabel $a)) }
    }
    if ($list.Items.Count) { $list.SelectedIndex = 0 }
    $list.EndUpdate()
    Update-BarIcon
    if (-not $list.Items.Count) { $pop.Hide(); return }
    $ph = [Math]::Min($list.Items.Count, 10) * $list.ItemHeight + [int](12 * $scale) + 4   # 10 lignes au plus, la suite defile ; +4 : pas de barre inutile
    $px = [Math]::Min($script:barX, [Windows.Forms.Screen]::PrimaryScreen.Bounds.Right - $popW - 4)
    # Barre des taches en haut : suggestions en dessous ; en bas : au-dessus
    $py = if ($script:tbEnHaut) { $script:tbBottom + [int](6 * $scale) } else { $script:tbTop - $ph - [int](6 * $scale) }
    $pop.Bounds = New-Object Drawing.Rectangle($px, $py, $popW, $ph)
    if (-not $pop.Visible) { $pop.Show() }
    [LanceurNative]::AttachToTaskbar($pop.Handle)
    [LanceurNative]::KeepOnTop($pop.Handle)
    if (-not $box.Focused) { $box.Focus() }
}

function Reset-Bar { $box.Text = ''; $pop.Hide(); $pic.Image = $script:loupe }

# Petit message temporaire affiche dans la barre vide
$flashTimer = New-Object Windows.Forms.Timer
$flashTimer.Interval = 2500
$flashTimer.Add_Tick({ $flashTimer.Stop(); [LanceurNative]::Placeholder($box.Handle, 'Rechercher...') })
function Show-Flash([string]$msg) {
    [LanceurNative]::Placeholder($box.Handle, $msg)
    $flashTimer.Stop(); $flashTimer.Start()
}

function Start-Choice {
    $app = if ($list.SelectedIndex -ge 0 -and $script:results.Count) { $script:results[$list.SelectedIndex] } else { $null }
    if ($box.Text.Trim() -eq ':alias') { Reset-Bar; Show-AliasManager; return }
    if ($script:aliasMode) {
        $alias = $script:aliasMode
        $cible = if ($app) { $app.Name } else { ($box.Text -split '=', 2)[1] }
        if ($cible.Trim()) {
            Add-Alias $alias $cible
            Reset-Bar
            Show-Flash ([char]0x2713 + " $alias $fleche $cible")
        }
        return
    }
    if (Invoke-Launch $app $box.Text) { Reset-Bar }
}

# Clic droit sur une suggestion : lui donner un alias
$itemMenu = New-Object Windows.Forms.ContextMenuStrip
[void]$itemMenu.Items.Add('Ajouter un alias', $null, {
    $i = $list.SelectedIndex
    if ($i -ge 0 -and $i -lt $script:results.Count) {
        # Prepare "=NomAppli" dans la barre, curseur au debut : il suffit de taper l'alias puis Entree
        $name = $script:results[$i].Name
        $pop.Hide()
        [LanceurNative]::Front($bar.Handle)
        $box.Focus()
        $box.Text = "=$name"
        $box.SelectionStart = 0
        $box.SelectionLength = 0
    }
})
# Clic droit > Ouvrir l'emplacement : l'Explorateur s'ouvre sur le programme (appli, jeu, raccourci) ou le disque.
# Affiche seulement si l'entree a un vrai fichier derriere (pas les pages Parametres, actions, sites).
# Les applis du Store en ont toujours un : leur paquet n'est cherche qu'au clic (ca prend un instant).
$miEmplacement = $itemMenu.Items.Add("Ouvrir l'emplacement", $null, {
    $i = $list.SelectedIndex
    if ($i -ge 0 -and $i -lt $script:results.Count) { $app = $script:results[$i]; Reset-Bar; [void](Open-Emplacement $app) }
})
# Clic droit > Desinstaller : silencieux (sans l'assistant du programme), une seule confirmation (Non par defaut),
# puis les restes a la corbeille. Suivi en arriere-plan : la barre reste utilisable.
# Clic droit > Masquer : l'element ne sort plus dans la recherche (ses alias marchent toujours)
[void]$itemMenu.Items.Add('Masquer', $null, {
    $i = $list.SelectedIndex
    if ($i -lt 0 -or $i -ge $script:results.Count) { return }
    $app = $script:results[$i]; Reset-Bar
    Add-Masque $app
    Write-Journal "Masque : $($app.Name) [$($app.Id)]"
    Show-Flash ([char]0x2713 + " $($app.Name) masqué")
})
$miDesinstaller = $itemMenu.Items.Add('Désinstaller', $null, {
    $i = $list.SelectedIndex
    if ($i -lt 0 -or $i -ge $script:results.Count) { return }
    $app = $script:results[$i]; Reset-Bar
    $s = Start-Desinstallation $app
    if ($s -and $s.Annule) { Show-Flash "Désinstallation de $($s.Nom) annulée"; return }
    if ($s) { [void]$script:desinstallations.Add($s); Show-Flash "Désinstallation de $($s.Nom)..."; $suiviDesinstall.Start() }
})
# Rechargement de la liste sans geler la barre : Get-StartApps (la partie lente) tourne dans un autre thread,
# la suite (rapide) se fait ici une fois la liste recue. $ApresImport : a faire ensuite (vider les caches d'icones...)
$script:importFond = $null
$importMinuterie = New-Object Windows.Forms.Timer
$importMinuterie.Interval = 100
$importMinuterie.Add_Tick({
    $j = $script:importFond
    if (-not $j -or -not $j.H.IsCompleted) { return }
    $importMinuterie.Stop(); $script:importFond = $null
    try { $liste = @($j.PS.EndInvoke($j.H)) } catch { $liste = $null; Write-Journal "Menu Demarrer illisible en arriere-plan : $($_.Exception.Message)" }
    $j.PS.Dispose(); $j.RS.Dispose()
    $r = if ($liste) { $liste[-1] } else { $null }
    if ($r -and $r.Base) {
        # Seule etape sur le fil de la barre : reprendre la liste (~40 ms avec les alias)
        $script:baseApps = @($r.Base); $script:jeuxStamp = $r.Jeux; $script:disqueStamp = $r.Disque
        $script:raccourcisStamp = $r.Racc; $script:menuStamp = $r.Menu; $script:appsLoadedAt = Get-Date
        Update-Aliases
    } else { Import-Apps }   # secours : chargement classique
    if ($j.Apres) { & $j.Apres }
    Start-PrechargementIcones
    if ($box.Focused -and $box.Text) { Show-Results }
})
function Start-ImportFond([scriptblock]$ApresImport) {
    if ($script:importFond) { return }   # deja en cours
    # Tout le rechargement (menu Demarrer, Panneau de configuration, jeux, disques) dans un thread a part,
    # qui ecrit aussi le cache disque lu au prochain demarrage
    $rs = [RunspaceFactory]::CreateRunspace(); $rs.ApartmentState = 'STA'; $rs.Open()
    $ps = [PowerShell]::Create(); $ps.Runspace = $rs
    [void]$ps.AddScript({
        param($core, $cacheListe)
        Add-Type -AssemblyName System.Windows.Forms, System.Drawing
        $importDiffere = $true; $script:sansShell = $true
        . $core
        Import-Apps
        try { $script:baseApps | Export-Clixml -LiteralPath $cacheListe -Depth 2 } catch {}
        [pscustomobject]@{ Base = $script:baseApps; Jeux = $script:jeuxStamp; Disque = $script:disqueStamp; Racc = $script:raccourcisStamp; Menu = $script:menuStamp }
    }.ToString()).AddArgument((Join-Path $PSScriptRoot 'LanceurCore.ps1')).AddArgument($cacheListe)
    $script:importFond = @{ PS = $ps; RS = $rs; H = $ps.BeginInvoke(); Apres = $ApresImport }
    $importMinuterie.Start()
}

$script:desinstallations = New-Object Collections.ArrayList
$suiviDesinstall = New-Object Windows.Forms.Timer
$suiviDesinstall.Interval = 1000
$suiviDesinstall.Add_Tick({
    foreach ($s in @($script:desinstallations)) {
        $etat = Get-EtatDesinstallation $s
        # L'Explorateur a pu etre ferme pour liberer les fichiers du programme : on le relance (barre des taches, bureau)
        if (-not (Get-Process explorer -ErrorAction SilentlyContinue)) { Start-Process explorer.exe; Write-Journal 'Explorateur relance' }
        if ($etat -eq 'encours' -and ((Get-Date) - $s.Debut).TotalMinutes -gt 15) { $etat = 'echec'; $s.Message = 'toujours pas finie après 15 minutes' }
        if ($etat -eq 'ok') {
            $script:desinstallations.Remove($s)
            $n = Clear-Restes $s
            Write-Journal "Desinstalle : $($s.Nom) ($n reste(s) a la corbeille)$(if ($s.Message) { ' - ' + $s.Message })"
            Start-ImportFond
            Show-Flash ([char]0x2713 + " $($s.Nom) désinstallé" + $(if ($n) { " · $n reste(s) à la corbeille" }) + $(if ($s.Message) { " · $($s.Message)" }))
        } elseif ($etat -eq 'echec') {
            # Echec : on le dit clairement (code MSI expliqué), rien n'est mis a la corbeille
            $script:desinstallations.Remove($s)
            Write-Journal "Echec de la desinstallation : $($s.Nom) - $($s.Message)"
            [void][Windows.Forms.MessageBox]::Show("La désinstallation de « $($s.Nom) » n'a pas abouti ($($s.Message)).`n`nRien n'a été mis à la corbeille.", 'Désinstaller', 'OK', 'Warning')
        }
    }
    if (-not $script:desinstallations.Count) { $suiviDesinstall.Stop() }
})
$itemMenu.Add_Opening({
    $i = $list.SelectedIndex
    $app = if ($i -ge 0 -and $i -lt $script:results.Count) { $script:results[$i] } else { $null }
    $miEmplacement.Visible = [bool]$app -and ((Test-AppliStore $app) -or [bool](Get-Emplacement $app))
    $miDesinstaller.Visible = [bool]$app -and [bool](Get-Desinstallable $app)
})
$list.ContextMenuStrip = $itemMenu
$list.Add_MouseDown({ if ($_.Button -eq 'Right') { $i = $list.IndexFromPoint($_.Location); if ($i -ge 0) { $list.SelectedIndex = $i } } })

$box.Add_GotFocus({ $n = $script:apps.Count; Update-AppsIfStale { Start-ImportFond }; if ($script:apps.Count -ne $n) { Start-PrechargementIcones }; if ($box.Text) { Show-Results } })
$box.Add_TextChanged({ if ($box.Text) { Show-Results } else { $pop.Hide(); $pic.Image = $script:loupe } })
$box.Add_KeyDown({
    param($s, $e)
    # Ctrl+Espace : vide le champ en gardant le curseur dedans
    if ($e.Control -and -not $e.Alt -and [int]$e.KeyCode -eq 32) { $e.SuppressKeyPress = $true; Reset-Bar; return }
    # Ctrl+Retour arriere : efface le mot precedent, comme partout
    # (par defaut une TextBox WinForms insere un caractere carre bizarre)
    if ($e.Control -and -not $e.Alt -and [int]$e.KeyCode -eq 8) {
        $e.SuppressKeyPress = $true
        $p = $box.SelectionStart
        if ($box.SelectionLength) { $box.SelectedText = ''; return }
        $avant = $box.Text.Substring(0, $p) -replace '\S*\s*$', ''
        $box.Text = $avant + $box.Text.Substring($p)
        $box.SelectionStart = $avant.Length
        return
    }
    switch ([int]$e.KeyCode) {   # 40 Bas, 38 Haut, 13 Entree, 27 Echap
        40 { if (-not $pop.Visible) { Show-Results } elseif ($list.SelectedIndex -lt $list.Items.Count - 1) { $list.SelectedIndex++ }; $e.SuppressKeyPress = $true }
        38 { if ($list.SelectedIndex -gt 0) { $list.SelectedIndex-- }; $e.SuppressKeyPress = $true }
        13 { $e.SuppressKeyPress = $true; Start-Choice }
        27 {   # Echap : vide la barre et rend le clavier a la fenetre d'avant
            $e.SuppressKeyPress = $true; Reset-Bar
            if ([LanceurNative]::Alive($script:fenAvant)) { [LanceurNative]::Front($script:fenAvant) }
        }
    }
})
# Lance au relachement du bouton gauche (MouseClick n'arrive pas toujours sur cette fenetre non activable)
$list.Add_MouseUp({ if ($_.Button -ne 'Left') { return }; $i = $list.IndexFromPoint($_.Location); if ($i -ge 0) { $list.SelectedIndex = $i; Start-Choice } })
$bar.Add_MouseDown({ [LanceurNative]::Front($bar.Handle); $box.Focus() })
$pic.Add_MouseDown({ [LanceurNative]::Front($bar.Handle); $box.Focus() })
$box.Add_MouseDown({ [LanceurNative]::Front($bar.Handle) })

# Clic ailleurs : vide la barre et cache les suggestions
# (sauf un clic sur la liste elle-meme : il doit arriver jusqu'a elle pour lancer l'appli)
$bar.Add_Deactivate({
    if ($pop.Visible -and $pop.Bounds.Contains([Windows.Forms.Control]::MousePosition)) { return }
    Reset-Bar
})

# Rester au-dessus de la barre des taches, et bien place
# Fait a chaque changement de fenetre au premier plan (crochet WinEvent), et toutes les 2 s par securite
$timer = New-Object Windows.Forms.Timer
$timer.Interval = 2000
$script:cachee = $false
$script:fenAvant = [IntPtr]::Zero
$syncBarre = {
    $f = [LanceurNative]::OtherForeground(); if ($f -ne [IntPtr]::Zero) { $script:fenAvant = $f }
    # Plein ecran (film, jeu...) : la barre des taches s'efface, la barre de recherche aussi
    if ([LanceurNative]::FullscreenApp()) {
        if (-not $script:cachee) { $pop.Hide(); [LanceurNative]::Hide($bar.Handle); $script:cachee = $true }
        return
    }
    if ($script:cachee) { [LanceurNative]::ShowNoActivate($bar.Handle); $script:cachee = $false }
    # Agrandie ou reduite malgre tout (raccourci Windows, autre logiciel) : on la remet normale, puis a sa place
    if ($bar.WindowState -ne 'Normal') { $bar.WindowState = 'Normal'; $script:lay = $null; Write-Journal "Remise en taille normale (Windows l'avait agrandie ou reduite)" }
    Update-Layout
    [LanceurNative]::AttachToTaskbar($bar.Handle)   # refait si l'Explorateur a redemarre
    [LanceurNative]::KeepOnTop($bar.Handle)
    Update-BoutonDemarrer   # refait si l'Explorateur a remis le bouton ou reorganise la barre des taches
}
$timer.Add_Tick($syncBarre)
$timer.Start()
[LanceurNative]::Changement = [Action]{ try { & $syncBarre } catch { Write-Journal "Recalage : $($_.Exception.Message)" } }
[LanceurNative]::SurveillerPremierPlan()

# Rafraichir la liste des apps toutes les 30 min, seulement quand on n'est pas en train de taper
$refresh = New-Object Windows.Forms.Timer
$refresh.Interval = 30 * 60 * 1000
$refresh.Add_Tick({ if (-not $box.Focused) { Start-ImportFond { $script:msiIcones = $null } } })   # cache d'icones garde : seules les nouvelles sont chargees
$refresh.Start()

# Raccourci global Ctrl+Alt+Espace, et touche Windows seule (si activee en haut du fichier)
$hk = New-Object LanceurNative
[void]$hk.Register(0x0002 -bor 0x0001 -bor 0x4000, 0x20)   # CTRL | ALT | NOREPEAT, ESPACE
if ($ToucheWindows) { $hk.StartWinKey() }
$hk.add_HotKey({
    $f = [LanceurNative]::OtherForeground(); if ($f -ne [IntPtr]::Zero) { $script:fenAvant = $f }
    if ($script:cachee) { [LanceurNative]::ShowNoActivate($bar.Handle); $script:cachee = $false }
    [LanceurNative]::Front($bar.Handle); $bar.Activate(); $box.Focus(); $box.SelectAll()
})

# Menu clic droit : quitter / modifier les alias
$menu = New-Object Windows.Forms.ContextMenuStrip
[void]$menu.Items.Add('Gerer les alias...', $null, { Reset-Bar; Show-AliasManager })
[void]$menu.Items.Add('Ouvrir le dossier des raccourcis', $null, { Reset-Bar; Start-Process explorer.exe "`"$raccourcisDir`"" })
# Elements masques : un clic en remet un dans la recherche (liste construite a l'ouverture du menu)
$miMasques = New-Object Windows.Forms.ToolStripMenuItem('Éléments masqués')
[void]$menu.Items.Add($miMasques)
$menu.Add_Opening({
    $miMasques.DropDownItems.Clear()
    $m = Get-Masques
    if (-not $m.Count) { $v = $miMasques.DropDownItems.Add('(aucun)'); $v.Enabled = $false; return }
    foreach ($id in @($m.Keys)) {
        $it = $miMasques.DropDownItems.Add("Remettre « $($m[$id]) »")
        $it.Tag = $id
        $it.Add_Click({ param($s) Remove-Masque $s.Tag; Write-Journal "Remis : $($s.Text)"; Show-Flash ([char]0x2713 + ' remis dans la recherche') })
    }
})
[void]$menu.Items.Add('Actualiser la liste des apps', $null, { Clear-IconesCache; Start-ImportFond { $script:icons = @{}; $script:iconParChemin = @{}; $script:msiIcones = $null } })
[void]$menu.Items.Add('-')
$miGauche = $menu.Items.Add('A gauche', $null, { Set-Cote 'Gauche' })
$miDroite = $menu.Items.Add('A droite', $null, { Set-Cote 'Droite' })
$menu.Add_Opening({ $miGauche.Checked = $script:cote -eq 'Gauche'; $miDroite.Checked = $script:cote -eq 'Droite' })   # coche le cote actuel
[void]$menu.Items.Add('-')
[void]$menu.Items.Add('Quitter la barre', $null, { Write-Journal 'Quitter (menu)'; Set-Content $stopFlag '' -ErrorAction SilentlyContinue; $bar.Close() })
$menuSombre = New-Object LanceurMenuSombre
foreach ($m in @($menu, $itemMenu, $miMasques.DropDown)) { $m.Renderer = $menuSombre; $m.Font = New-Object Drawing.Font('Segoe UI', 10) }
$bar.ContextMenuStrip = $menu
$box.ContextMenuStrip = $menu
$pic.ContextMenuStrip = $menu

# ---- Demarrage : a l'ecran d'abord, la liste des applis juste apres ----
# Apres l'ouverture de session, la barre prend sa place le plus tot possible ; la liste des applis, la partie la plus lente,
# se charge des que la boucle de messages tourne (taper avant ne trouve juste rien pendant moins d'une seconde).
$bar.Show(); [Windows.Forms.Application]::DoEvents()
Write-Journal ("A l'ecran {0} ms apres le lancement" -f $chronoDemarrage.ElapsedMilliseconds)
$premierChargement = New-Object Windows.Forms.Timer
$premierChargement.Interval = 1
$premierChargement.Add_Tick({
    $premierChargement.Stop()
    # Liste du dernier lancement tout de suite (cache disque), puis rechargement complet en arriere-plan
    $depuisCache = $false
    if (Test-Path -LiteralPath $cacheListe) {
        try { $script:baseApps = @(Import-Clixml -LiteralPath $cacheListe); Update-Aliases; $depuisCache = $script:baseApps.Count -gt 0 }
        catch { Write-Journal "Cache de la liste illisible : $($_.Exception.Message)" }
    }
    if ($depuisCache) { Start-ImportFond } else { Import-Apps; Start-ImportFond }
    Start-PrechargementIcones
    Write-Journal ("Prete : liste des applis chargee {0} ms apres le lancement" -f $chronoDemarrage.ElapsedMilliseconds)
})
$premierChargement.Start()

try { [Windows.Forms.Application]::Run($bar) }
catch { Write-Journal "Arret sur erreur : $($_.Exception.Message)" }
if ($script:demarrerCache) { [void][LanceurNative]::StartButton($true, 0) }   # rend le bouton Demarrer quand la barre se ferme
Write-Journal 'Arret'
$mutex.ReleaseMutex()
