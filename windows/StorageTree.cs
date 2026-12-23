// StorageTree for Windows: scan this PC and browse disk usage as a circle or as bars.
//
// Build:       powershell -ExecutionPolicy Bypass -File windows\build.ps1
// Self-check:  StorageTree.exe --test
// Text only:   StorageTree.exe --scan
// Pictures:    StorageTree.exe --screenshots <folder>   (made-up sample data, not your files)
// Update now:  StorageTree.exe --update   (what "Install and Restart" does, without asking)
//
// Written for the C# 5 compiler that comes with Windows, so nothing has to be installed to build it.
// Read-only: your files are never deleted, moved or sent anywhere. The only thing it contacts is GitHub, to look for a newer version.
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using System.Security.Cryptography;
using System.Security.Principal;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Web.Script.Serialization;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Markup;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using Microsoft.Win32;
using Microsoft.Win32.SafeHandles;

[assembly: AssemblyTitle("StorageTree")]
[assembly: AssemblyProduct("StorageTree")]
[assembly: TargetFramework(".NETFramework,Version=v4.8", FrameworkDisplayName = ".NET Framework 4.8")]

static class Native
{
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    public static extern SafeFileHandle CreateFile(string path, uint access, uint share, IntPtr security, uint how, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)] public static extern bool GetFileInformationByHandleEx(SafeFileHandle file, int what, IntPtr buffer, int length);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] public static extern bool CreateHardLink(string path, string existing, IntPtr security);
    [DllImport("ntdll.dll")] public static extern int RtlAdjustPrivilege(int privilege, bool enable, bool thread, out byte was);
    [DllImport("dwmapi.dll")] public static extern int DwmSetWindowAttribute(IntPtr window, int what, ref int value, int size);
}

static class Text
{
    /// Memory in the same binary units File Explorer uses.
    public static string Size(long bytes)
    {
        string[] units = { "bytes", "KB", "MB", "GB", "TB" };
        double b = bytes;
        int i = 0;
        while (b >= 999.5 && i < 4) { b /= 1024; i++; }
        return b.ToString(i > 2 && b < 100 ? "0.0" : "0", CultureInfo.InvariantCulture) + " " + units[i];
    }
    public static string Percent(long n, long total)
    {
        double p = total > 0 ? (double)n / total * 100 : 0;
        return p > 0 && p < 0.1 ? "<0.1%" : p.ToString("0.0", CultureInfo.InvariantCulture) + "%";
    }
}

// ---- Scan ----

/// One thing in a folder, read straight from Windows' answer. Only valid inside the callback.
struct Entry
{
    public IntPtr At;  // a FILE_ID_BOTH_DIR_INFO
    public uint Attributes { get { return (uint)Marshal.ReadInt32(At, 56); } }
    public long Size { get { return Marshal.ReadInt64(At, 48); } }  // space used on disk; zero for cloud files that are not downloaded
    public long Id { get { return Marshal.ReadInt64(At, 96); } }    // the same for every hard link to one file
    public string Name { get { return Marshal.PtrToStringUni(IntPtr.Add(At, 104), Marshal.ReadInt32(At, 60) / 2); } }
    public bool IsDir { get { return (Attributes & 0x10) != 0; } }

    /// False for links to other places, which would count things twice or never end, and for cloud folders that are not on this disk.
    public bool Enter
    {
        get
        {
            if ((Attributes & 0x40000) != 0) return false;
            if ((Attributes & 0x400) == 0) return true;
            return ((uint)Marshal.ReadInt32(At, 64) & 0xFFFF0FFF) == 0x9000001A;  // ordinary folders that OneDrive or similar looks after
        }
    }
}

/// Every folder on the disk. Files are not kept: they are read again when a folder is opened.
sealed class Tree
{
    struct Folder
    {
        public long Size;  // bytes on disk, including everything inside
        public int Parent, First, Count;  // subfolders sit next to each other in `folders`
        public string Name;
    }
    Folder[] folders = new Folder[1 << 16];
    // ponytail: remembers every file, about 25 MB per million, because Windows does not say here which ones have hard links.
    readonly Dictionary<long, int> owners = new Dictionary<long, int>();  // file -> the one folder its bytes count in
    public readonly List<int> Denied = new List<int>();
    public int Count;
    public long Files, Bytes, Total, Free;  // Total and Free describe the disk; zero when unknown

    const int Room = 1 << 17;

    /// Calls `each` for everything in a folder. Returns 0 or a Windows error number.
    static int Read(string path, IntPtr buffer, Action<Entry> each)
    {
        // Opens the folder itself, never what a link points to. Backup access lets an administrator read protected folders.
        using (SafeFileHandle folder = Native.CreateFile(@"\\?\" + path + (path.Length == 2 ? @"\" : ""), 1, 7, IntPtr.Zero, 3, 0x02200000, IntPtr.Zero))
        {
            if (folder.IsInvalid) return Marshal.GetLastWin32Error();
            while (Native.GetFileInformationByHandleEx(folder, 10, buffer, Room))
            {
                for (IntPtr at = buffer; ; )
                {
                    var e = new Entry { At = at };
                    int length = Marshal.ReadInt32(at, 60);
                    bool dots = e.IsDir && (length == 2 || length == 4) && Marshal.ReadInt16(at, 104) == '.' && (length == 2 || Marshal.ReadInt16(at, 106) == '.');
                    if (!dots) each(e);
                    int step = Marshal.ReadInt32(at, 0);
                    if (step == 0) break;
                    at = IntPtr.Add(at, step);
                }
            }
            int error = Marshal.GetLastWin32Error();
            return error == 18 ? 0 : error;  // 18: no more files
        }
    }

    int Add(int parent, string name)
    {
        if (Count == folders.Length) Array.Resize(ref folders, Count * 2);
        folders[Count] = new Folder { Parent = parent, Name = name };
        return Count++;
    }

    /// Runs on one background thread. `progress` is called there about twice a second.
    public void Scan(string root, Action<string> progress = null)
    {
        IntPtr buffer = Marshal.AllocHGlobal(Room);
        try
        {
            Add(-1, root.TrimEnd('\\'));
            Stopwatch clock = Stopwatch.StartNew();
            // The folder list doubles as the work queue: new folders are added at the end.
            for (int i = 0; i < Count; i++)
            {
                string path = PathOf(i);
                if (progress != null && clock.ElapsedMilliseconds > 500) { progress(path); clock.Restart(); }
                long own = 0;
                int first = Count;
                int error = Read(path, buffer, e =>
                {
                    if (e.IsDir) { if (e.Enter) Add(i, e.Name); return; }
                    Files++;
                    long size = e.Size;
                    if (size == 0 || owners.ContainsKey(e.Id)) return;
                    owners[e.Id] = i;
                    own += size;
                });
                if (i == 0 && error != 0) throw new Win32Exception(error);
                folders[i].Size = own;
                folders[i].First = first;
                folders[i].Count = Count - first;
                Bytes += own;
                if (error != 0 && error != 2 && error != 3) Denied.Add(i);  // 2 and 3: gone since it was listed
            }
        }
        finally { Marshal.FreeHGlobal(buffer); }
        // Parents always come before children, so one pass backwards rolls sizes up.
        for (int i = Count - 1; i > 0; i--) folders[folders[i].Parent].Size += folders[i].Size;
    }

    /// Scans the disk Windows is on.
    public static Tree OfThisPC(Action<Tree, string> progress)
    {
        string root = Path.GetPathRoot(Environment.GetFolderPath(Environment.SpecialFolder.Windows));
        var tree = new Tree();
        tree.Scan(root, path => progress(tree, path));
        var disk = new DriveInfo(root);
        tree.Total = disk.TotalSize;
        tree.Free = disk.TotalFreeSpace;
        return tree;
    }

    public long SizeOf(int i) { return folders[i].Size; }
    public string PathOf(int i)
    {
        var parts = new Stack<string>();
        for (; i >= 0; i = folders[i].Parent) parts.Push(folders[i].Name);
        return string.Join("\\", parts);
    }

    /// The scanned folder at a path, or -1.
    public int Find(string path)
    {
        string root = folders[0].Name + "\\";
        if (!path.StartsWith(root, StringComparison.OrdinalIgnoreCase)) return -1;
        int i = 0;
        foreach (string part in path.Substring(root.Length).Split(new[] { '\\' }, StringSplitOptions.RemoveEmptyEntries))
        {
            Folder f = folders[i];
            i = -1;
            for (int j = f.First; j < f.First + f.Count; j++) if (folders[j].Name.Equals(part, StringComparison.OrdinalIgnoreCase)) { i = j; break; }
            if (i < 0) return -1;
        }
        return i;
    }

    static List<Item> Sorted(IEnumerable<Item> items) { return items.OrderByDescending(x => x.Size).ToList(); }

    /// Everything directly inside a scanned folder, largest first.
    public List<Item> Children(int i)
    {
        var result = new List<Item>();
        if (i < 0) return result;
        var present = new HashSet<string>();
        var seen = new HashSet<long>();
        string path = PathOf(i);
        IntPtr buffer = Marshal.AllocHGlobal(Room);
        try
        {
            Read(path, buffer, e =>
            {
                string name = e.Name;
                if (e.IsDir) { present.Add(name); return; }
                int owner;
                long size = e.Size;
                if (size > 0 && ((owners.TryGetValue(e.Id, out owner) && owner != i) || !seen.Add(e.Id))) size = 0;  // counted at another link
                result.Add(new Item { Name = name, Size = size, Kind = Kind.File, Detail = path + "\\" + name });
            });
        }
        finally { Marshal.FreeHGlobal(buffer); }
        Folder f = folders[i];
        for (int j = f.First; j < f.First + f.Count; j++)
            if (present.Contains(folders[j].Name)) result.Add(new Item { Name = folders[j].Name, Size = folders[j].Size, Kind = Kind.Folder, Id = j, Detail = path + "\\" + folders[j].Name });
        return Sorted(result);
    }

    public static readonly string[,] Categories =
    {
        { "Applications", @"\Program Files, \Program Files (x86), AppData\Local\Programs" },
        { "Files and folders", "Your user folder (Desktop, Documents, Downloads and more), and your own folders on the disk" },
        { "Photos, video and music", "Pictures, Videos and Music in your user folder" },
        { "Developer tools", "Folders starting with a dot, go and scoop in your user folder" },
        { "App data", @"AppData in your user folder, \ProgramData" },
        { "Windows and system", @"\Windows, \Recovery, page file, hibernation file" },
        { "Other users", @"\Users" }
    };
    static readonly HashSet<string> systemFolders = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
        { "Windows", "Windows.old", "Recovery", "Boot", "PerfLogs", "System Volume Information", "Config.Msi", "MSOCache", "Documents and Settings", "ESD", "Intel", "AMD", "NVIDIA", "Drivers" };

    static bool Is(string a, params string[] names) { return names.Contains(a, StringComparer.OrdinalIgnoreCase); }

    /// Splits the disk so that every scanned byte lands in exactly one category.
    public List<Item>[] Categorize(string home)
    {
        const int apps = 0, own = 1, media = 2, dev = 3, appData = 4, system = 5, others = 6;
        var result = Enumerable.Range(0, 7).Select(n => new List<Item>()).ToArray();
        int users = Find(folders[0].Name + @"\Users"), me = Find(home);
        if (me >= 0 && folders[me].Parent != users) me = -1;  // an unusual place, already counted with the folder it is in
        foreach (Item top in Children(0))
        {
            if (top.Kind == Kind.File) result[system].Add(top);
            else if (top.Id == users) { }
            else if (Is(top.Name, "Program Files", "Program Files (x86)", "Program Files (Arm)")) result[apps].AddRange(Children(top.Id));
            else if (Is(top.Name, "ProgramData")) result[appData].AddRange(Children(top.Id));
            else result[systemFolders.Contains(top.Name) || top.Name.StartsWith("$") ? system : own].Add(top);
        }
        foreach (Item user in Children(users)) if (user.Kind == Kind.File || user.Id != me) result[others].Add(user);
        foreach (Item x in Children(me))
        {
            bool folder = x.Kind == Kind.Folder;
            if (folder && Is(x.Name, "AppData"))
            {
                foreach (Item a in Children(x.Id))
                {
                    if (a.Kind != Kind.Folder || !Is(a.Name, "Local")) { result[appData].Add(a); continue; }
                    foreach (Item b in Children(a.Id))
                        if (b.Kind == Kind.Folder && Is(b.Name, "Programs")) result[apps].AddRange(Children(b.Id)); else result[appData].Add(b);
                }
            }
            else if (folder && Is(x.Name, "Pictures", "Videos", "Music")) result[media].Add(x);
            else if (x.Name.StartsWith(".") || (folder && Is(x.Name, "go", "scoop"))) result[dev].Add(x);
            else result[own].Add(x);
        }
        return result.Select(g => Sorted(g)).ToArray();
    }

    public List<Item> Overview(List<Item>[] groups)
    {
        var result = new List<Item>();
        for (int i = 0; i < groups.Length; i++)
            if (groups[i].Count > 0) result.Add(new Item { Name = Categories[i, 0], Detail = Categories[i, 1], Size = groups[i].Sum(x => x.Size), Kind = Kind.Category, Id = i });
        if (Total > 0)
        {
            long missing = Total - Free - folders[0].Size;
            if (missing > 0) result.Add(new Item { Name = "Could not be read", Detail = "Protected folders, restore points and the disk's own records", Size = missing, Kind = Kind.Gap });
            result.Add(new Item { Name = "Free space", Detail = "Available on this disk", Size = Free, Kind = Kind.Free });
        }
        return Sorted(result);
    }
}

enum Kind { Folder, File, Category, Gap, Free }

sealed class Item
{
    public string Name, Detail;  // Detail is the path for files and folders
    public long Size;
    public Kind Kind;
    public int Id;  // which folder or category
    public bool Opens { get { return Kind == Kind.Folder || Kind == Kind.Category; } }
    public string RealPath { get { return Kind == Kind.Folder || Kind == Kind.File ? Detail : null; } }

    // How it looks in the list right now.
    public int Index;
    public string Share = "";
    public Brush Color;
    public bool Lit;
    public override string ToString() { return Name + ", " + Text.Size(Size) + ", " + Share; }  // what a screen reader says
}

// ---- Updates ----

sealed class Update
{
    public const string Feed = "https://api.github.com/repos/brandonchanfennimore/StorageTree/releases/latest";
    public const string DownloadPage = "https://github.com/brandonchanfennimore/StorageTree/releases/latest";
    public string Version, File, Sha256;

    /// Set by build.ps1. "0.0" means built from source: such a copy does not look for updates by itself.
    public static string Current
    {
        get
        {
            var a = (AssemblyInformationalVersionAttribute)Attribute.GetCustomAttribute(typeof(Update).Assembly, typeof(AssemblyInformationalVersionAttribute));
            return a == null ? "0.0" : a.InformationalVersion;
        }
    }

    static int[] Parts(string version)
    {
        int n;
        return version.Split('.').Select(p => int.TryParse(p, out n) ? n : 0).Concat(new[] { 0, 0, 0 }).Take(3).ToArray();
    }
    public static bool IsNewer(string a, string b)
    {
        int[] x = Parts(a), y = Parts(b);
        for (int i = 0; i < 3; i++) if (x[i] != y[i]) return x[i] > y[i];
        return false;
    }

    /// Reads GitHub's description of a release.
    public static Update Parse(string release)
    {
        var r = new JavaScriptSerializer { MaxJsonLength = 1 << 24 }.Deserialize<Dictionary<string, object>>(release);
        foreach (object item in (System.Collections.IEnumerable)r["assets"])
        {
            var asset = (Dictionary<string, object>)item;
            object digest;
            if ((string)asset["name"] != "StorageTree-Setup.exe" || !asset.TryGetValue("digest", out digest)) continue;
            string sum = digest as string ?? "";
            if (sum.StartsWith("sha256:")) return new Update { Version = ((string)r["tag_name"]).TrimStart('v'), File = (string)asset["browser_download_url"], Sha256 = sum.Substring(7) };
        }
        throw new Exception("The latest release has no download for Windows.");
    }

    static WebClient Client()
    {
        var web = new WebClient { Encoding = Encoding.UTF8 };
        web.Headers[HttpRequestHeader.UserAgent] = "StorageTree";  // GitHub refuses requests without one
        return web;
    }

    /// The newest release, or null when this copy is up to date.
    public static async Task<Update> Find(string feed)
    {
        using (WebClient web = Client())
        {
            Update update = Parse(await web.DownloadStringTaskAsync(feed));
            return IsNewer(update.Version, Current) ? update : null;
        }
    }

    /// Downloads the new version's setup, checks it and starts it. The setup waits for this copy to end, then opens the new one.
    public async Task Install()
    {
        string setup = Path.Combine(Path.GetTempPath(), "StorageTree-Setup.exe");
        using (WebClient web = Client())
        {
            byte[] data = await web.DownloadDataTaskAsync(File);
            using (SHA256 sha = SHA256.Create())
                if (!string.Equals(BitConverter.ToString(sha.ComputeHash(data)).Replace("-", ""), Sha256, StringComparison.OrdinalIgnoreCase))
                    throw new Exception("The download is damaged.");
            System.IO.File.WriteAllBytes(setup, data);
        }
        Program.Running.Dispose();  // the setup refuses to start while this exists
        Process.Start(new ProcessStartInfo(setup, "/SILENT /SUPPRESSMSGBOXES /NORESTART") { UseShellExecute = false });
    }
}

// ---- Views ----

static class Theme
{
    static readonly int[] light = { 0x257de0, 0xf47230, 0x00b894, 0xf2a600, 0xee7fac, 0x008a17, 0x6a4ce2 };
    static readonly int[] dark = { 0x338ced, 0xe76624, 0x00a888, 0xd28e05, 0xe24d8b, 0x0aac23, 0x9887ef };
    public static Brush[] Palette;
    public static Brush Back, Fore, Mute, Link, Rest, Free, Hover, Selected, Line;
    public static bool Dark;

    static Brush Solid(Color c) { var b = new SolidColorBrush(c); b.Freeze(); return b; }
    static Brush Solid(int rgb, byte alpha = 255) { return Solid(Color.FromArgb(alpha, (byte)(rgb >> 16), (byte)(rgb >> 8), (byte)rgb)); }

    public static bool SystemIsDark()
    {
        object v = Registry.GetValue(@"HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize", "AppsUseLightTheme", 1);
        return v is int && (int)v == 0;
    }

    public static void Apply(bool isDark, ResourceDictionary to)
    {
        Dark = isDark;
        Palette = (isDark ? dark : light).Select(c => Solid(c)).ToArray();
        Back = Solid(isDark ? 0x202020 : 0xf6f6f6);
        Fore = Solid(isDark ? 0xf2f2f2 : 0x1d1d1f);
        Mute = Solid(isDark ? 0xa6a6ac : 0x62626a);
        Link = Solid(isDark ? 0x6cb4ff : 0x0b62c4);
        Rest = Solid(isDark ? 0x6b6f78 : 0xa9adb5);
        Free = Solid(isDark ? 0x34373d : 0xe3e5ea);
        Hover = Solid(isDark ? 0xffffff : 0x000000, 18);
        Selected = Solid(isDark ? 0xffffff : 0x000000, 34);
        Line = Solid(isDark ? 0x4a4a4f : 0xcfcfd4);
        if (SystemParameters.HighContrast)
        {
            Back = SystemColors.WindowBrush;
            Fore = Mute = Line = SystemColors.WindowTextBrush;
            Link = SystemColors.HotTrackBrush;
        }
        to["Back"] = Back; to["Fore"] = Fore; to["Mute"] = Mute; to["Link"] = Link;
        to["Hover"] = Hover; to["Selected"] = Selected; to["Line"] = Line;
    }

    public const string Styles = @"
<ResourceDictionary xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' xmlns:x='http://schemas.microsoft.com/winfx/2006/xaml'>
  <Style x:Key='Focus'><Setter Property='Control.Template'><Setter.Value><ControlTemplate>
    <Rectangle Margin='-2' RadiusX='6' RadiusY='6' Stroke='{DynamicResource Link}' StrokeThickness='2'/></ControlTemplate></Setter.Value></Setter></Style>
  <Style TargetType='Button'>
    <Setter Property='Foreground' Value='{DynamicResource Fore}'/><Setter Property='Background' Value='Transparent'/>
    <Setter Property='BorderBrush' Value='{DynamicResource Line}'/><Setter Property='BorderThickness' Value='1'/>
    <Setter Property='Padding' Value='12,5'/><Setter Property='FocusVisualStyle' Value='{StaticResource Focus}'/>
    <Setter Property='Template'><Setter.Value><ControlTemplate TargetType='Button'>
      <Border Background='{TemplateBinding Background}' BorderBrush='{TemplateBinding BorderBrush}' BorderThickness='{TemplateBinding BorderThickness}' CornerRadius='5'>
        <Border x:Name='over' CornerRadius='4' Padding='{TemplateBinding Padding}'><ContentPresenter HorizontalAlignment='Center' VerticalAlignment='Center'/></Border></Border>
      <ControlTemplate.Triggers>
        <Trigger Property='IsMouseOver' Value='True'><Setter TargetName='over' Property='Background' Value='{DynamicResource Hover}'/></Trigger>
        <Trigger Property='IsPressed' Value='True'><Setter TargetName='over' Property='Background' Value='{DynamicResource Selected}'/></Trigger>
        <Trigger Property='IsEnabled' Value='False'><Setter Property='Opacity' Value='0.4'/></Trigger>
      </ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter></Style>
  <Style TargetType='RadioButton'>
    <Setter Property='Foreground' Value='{DynamicResource Fore}'/><Setter Property='FocusVisualStyle' Value='{StaticResource Focus}'/>
    <Setter Property='Template'><Setter.Value><ControlTemplate TargetType='RadioButton'>
      <Border x:Name='box' Background='Transparent' BorderBrush='{DynamicResource Line}' BorderThickness='1' CornerRadius='5' Padding='12,5'><ContentPresenter/></Border>
      <ControlTemplate.Triggers>
        <Trigger Property='IsMouseOver' Value='True'><Setter TargetName='box' Property='Background' Value='{DynamicResource Hover}'/></Trigger>
        <Trigger Property='IsChecked' Value='True'><Setter TargetName='box' Property='Background' Value='{DynamicResource Selected}'/><Setter TargetName='box' Property='BorderBrush' Value='{DynamicResource Mute}'/></Trigger>
      </ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter></Style>
  <Style TargetType='ListBoxItem'>
    <Setter Property='FocusVisualStyle' Value='{StaticResource Focus}'/><Setter Property='Margin' Value='2,0'/>
    <Setter Property='Template'><Setter.Value><ControlTemplate TargetType='ListBoxItem'>
      <Border x:Name='box' Background='Transparent' CornerRadius='6'><ContentPresenter/></Border>
      <ControlTemplate.Triggers><Trigger Property='IsSelected' Value='True'><Setter TargetName='box' Property='Background' Value='{DynamicResource Selected}'/></Trigger></ControlTemplate.Triggers>
    </ControlTemplate></Setter.Value></Setter></Style>
  <Style TargetType='ScrollBar'>
    <Setter Property='Width' Value='12'/>
    <Setter Property='Template'><Setter.Value><ControlTemplate TargetType='ScrollBar'>
      <Grid Background='Transparent'><Track x:Name='PART_Track' IsDirectionReversed='True'>
        <Track.DecreaseRepeatButton><RepeatButton Command='ScrollBar.PageUpCommand' Opacity='0' Focusable='False'/></Track.DecreaseRepeatButton>
        <Track.IncreaseRepeatButton><RepeatButton Command='ScrollBar.PageDownCommand' Opacity='0' Focusable='False'/></Track.IncreaseRepeatButton>
        <Track.Thumb><Thumb><Thumb.Template><ControlTemplate TargetType='Thumb'>
          <Border Background='Transparent'><Border Background='{DynamicResource Mute}' Opacity='0.6' CornerRadius='3' Width='6'/></Border></ControlTemplate></Thumb.Template></Thumb></Track.Thumb>
      </Track></Grid></ControlTemplate></Setter.Value></Setter></Style>
</ResourceDictionary>";
}

/// Base for the two views that draw themselves.
abstract class Canvas2 : FrameworkElement
{
    static readonly Typeface regular = new Typeface("Segoe UI");
    static readonly Typeface bold = new Typeface(new FontFamily("Segoe UI"), FontStyles.Normal, FontWeights.SemiBold, FontStretches.Normal);

    protected void Write(DrawingContext dc, string text, double x, double y, double width, double size, Brush color,
                         TextAlignment align = TextAlignment.Left, bool heavy = false)
    {
        if (width < 1) return;
        var t = new FormattedText(text, CultureInfo.CurrentCulture, FlowDirection.LeftToRight, heavy ? bold : regular, size, color, VisualTreeHelper.GetDpi(this).PixelsPerDip);
        t.MaxTextWidth = width;
        t.MaxLineCount = 1;
        t.Trimming = TextTrimming.CharacterEllipsis;
        t.TextAlignment = align;
        dc.DrawText(t, new Point(x, y));
    }
}

sealed class Slice
{
    public string Name;
    public long Size;
    public Brush Color, LabelColor;
    public bool Opens;
}

struct Hit
{
    public int Slice;  // -1 for none
    public bool InHole;
}

/// The chart, as a circle or as bars.
sealed class Chart : Canvas2
{
    public List<Slice> Slices = new List<Slice>();
    public long Total;
    public string Title = "";
    public bool CanGoBack, AsBar;
    public int Hover = -1;
    public Action<int> OnHover = i => { }, OnOpen = i => { };
    public Action OnBack = () => { };

    const double Heading = 64;
    double Radius { get { return Math.Max(1, Math.Min(ActualWidth, ActualHeight) / 2 - 4); } }
    double Hole { get { return Radius * 0.575; } }
    Point Middle { get { return new Point(ActualWidth / 2, Radius + 4); } }
    double RowHeight { get { return Math.Max(1, Math.Min(46, (ActualHeight - Heading) / Math.Max(Slices.Count, 1))); } }

    public Hit Find(Point p)
    {
        var none = new Hit { Slice = -1 };
        if (AsBar)
        {
            int row = (int)Math.Floor((p.Y - Heading) / RowHeight);
            return p.X >= 0 && p.X <= ActualWidth && row >= 0 && row < Slices.Count ? new Hit { Slice = row } : none;
        }
        double x = p.X - Middle.X, y = p.Y - Middle.Y, d = Math.Sqrt(x * x + y * y);
        if (d <= Hole) return new Hit { Slice = -1, InHole = true };
        if (d >= Radius || Total <= 0) return none;
        double angle = Math.Atan2(x, -y) / (2 * Math.PI);
        if (angle < 0) angle += 1;
        double left = angle * Total;
        for (int i = 0; i < Slices.Count; i++)
        {
            left -= Slices[i].Size;
            if (left < 0) return new Hit { Slice = i };
        }
        return none;
    }

    protected override void OnMouseMove(MouseEventArgs e)
    {
        Hit at = Find(e.GetPosition(this));
        bool clickable = at.Slice >= 0 ? Slices[at.Slice].Opens : at.InHole && CanGoBack;
        Cursor = clickable ? Cursors.Hand : Cursors.Arrow;
        if (at.Slice != Hover) OnHover(at.Slice);
    }
    protected override void OnMouseLeave(MouseEventArgs e) { OnHover(-1); }
    protected override void OnMouseLeftButtonUp(MouseButtonEventArgs e)
    {
        Hit at = Find(e.GetPosition(this));
        if (at.Slice >= 0) { if (Slices[at.Slice].Opens) OnOpen(at.Slice); }
        else if (at.InHole && CanGoBack) OnBack();
    }

    protected override void OnRender(DrawingContext dc)
    {
        dc.DrawRectangle(Brushes.Transparent, null, new Rect(RenderSize));  // so the pointer is seen everywhere
        if (AsBar) DrawBars(dc); else DrawRing(dc);
    }

    void Fill(DrawingContext dc, int i, Geometry shape, Pen edge)
    {
        dc.PushOpacity(Hover < 0 || Hover == i ? 1 : 0.35);
        dc.DrawGeometry(Slices[i].Color, null, shape);
        dc.Pop();
        if (edge != null) dc.DrawGeometry(null, edge, shape);
    }

    void DrawBars(DrawingContext dc)
    {
        double w = ActualWidth, room = 80, thick = Math.Max(2, Math.Min(16, RowHeight - 20));
        Write(dc, Text.Size(Total), 0, -4, w, 28, Theme.Fore, TextAlignment.Left, true);
        Write(dc, Title, 0, 36, w, 13, Theme.Mute);
        double largest = Math.Max(1, Slices.Count == 0 ? 1 : Slices.Max(s => s.Size));
        for (int i = 0; i < Slices.Count; i++)
        {
            Slice s = Slices[i];
            double y = Heading + i * RowHeight, length = Math.Max(2, Math.Max(0, w - room) * s.Size / largest), r = Math.Min(4, Math.Min(length, thick) / 2);
            Write(dc, s.Name, 0, y - 1, w - 60, 13, Theme.Fore);
            if (Hover == i) Write(dc, Text.Percent(s.Size, Total), w - 60, y - 1, 60, 13, Theme.Mute, TextAlignment.Right);
            // Rounded at the end, square at the baseline.
            var shape = new StreamGeometry();
            using (StreamGeometryContext g = shape.Open())
            {
                double top = y + 18, end = top + thick;
                g.BeginFigure(new Point(0, top), true, true);
                g.LineTo(new Point(length - r, top), false, false);
                g.ArcTo(new Point(length, top + r), new Size(r, r), 0, false, SweepDirection.Clockwise, false, false);
                g.LineTo(new Point(length, end - r), false, false);
                g.ArcTo(new Point(length - r, end), new Size(r, r), 0, false, SweepDirection.Clockwise, false, false);
                g.LineTo(new Point(0, end), false, false);
            }
            Fill(dc, i, shape, null);
            Write(dc, Text.Size(s.Size), length + 8, y + 18 + thick / 2 - 8, room - 8, 12, Theme.Mute);
        }
    }

    static Point At(Point c, double radius, double degrees)
    {
        double a = degrees * Math.PI / 180;
        return new Point(c.X + radius * Math.Cos(a), c.Y + radius * Math.Sin(a));
    }

    void DrawRing(DrawingContext dc)
    {
        Point c = Middle;
        double outer = Radius, hole = Hole, mid = (outer + hole) / 2, start = -90;
        var whole = new GeometryGroup();  // even-odd, so the smaller circle is a hole
        whole.Children.Add(new EllipseGeometry(c, outer, outer));
        whole.Children.Add(new EllipseGeometry(c, hole, hole));
        if (Total == 0) dc.DrawGeometry(Theme.Free, null, whole);
        var gap = new Pen(Theme.Back, 2);
        for (int i = 0; i < Slices.Count; i++)
        {
            Slice s = Slices[i];
            if (s.Size <= 0) continue;
            double sweep = (double)s.Size / Total * 360, end = start + sweep;
            if (sweep >= 359.9) Fill(dc, i, whole, null);
            else
            {
                var shape = new StreamGeometry();
                using (StreamGeometryContext g = shape.Open())
                {
                    g.BeginFigure(At(c, outer, start), true, true);
                    g.ArcTo(At(c, outer, end), new Size(outer, outer), 0, sweep > 180, SweepDirection.Clockwise, true, false);
                    g.LineTo(At(c, hole, end), true, false);
                    g.ArcTo(At(c, hole, start), new Size(hole, hole), 0, sweep > 180, SweepDirection.Counterclockwise, true, false);
                }
                Fill(dc, i, shape, gap);
            }
            if (sweep > 17)
            {
                Point p = At(c, mid, start + sweep / 2);
                Write(dc, Math.Round((double)s.Size / Total * 100).ToString(CultureInfo.InvariantCulture) + "%", p.X - 30, p.Y - 9, 60, 13, s.LabelColor, TextAlignment.Center, true);
            }
            start = end;
        }
        Slice over = Hover >= 0 && Hover < Slices.Count ? Slices[Hover] : null;
        double w = hole * 1.6, x = c.X - w / 2;
        Write(dc, Text.Size(over != null ? over.Size : Total), x, c.Y - 40, w, 30, Theme.Fore, TextAlignment.Center, true);
        Write(dc, over != null ? over.Name : Title, x, c.Y + 6, w, 13, Theme.Mute, TextAlignment.Center);
        if (over != null) Write(dc, Text.Percent(over.Size, Total), x, c.Y + 28, w, 13, Theme.Mute, TextAlignment.Center);
        else if (CanGoBack) Write(dc, "Go back", x, c.Y + 28, w, 13, Theme.Link, TextAlignment.Center);
    }
}

/// One row of the list. It shows the Item it is bound to.
sealed class Row : Canvas2
{
    public Row()
    {
        Height = 48;
        DataContextChanged += (s, e) => InvalidateVisual();
    }
    public Item Item { get { return DataContext as Item; } }

    protected override void OnRender(DrawingContext dc)
    {
        Item item = Item;
        dc.DrawRoundedRectangle(item != null && item.Lit ? Theme.Hover : Brushes.Transparent, null, new Rect(RenderSize), 6, 6);
        if (item == null) return;
        dc.DrawRoundedRectangle(item.Color, null, new Rect(10, 11, 12, 12), 3, 3);
        double right = 90, w = ActualWidth - 32 - right - 20, x = ActualWidth - right - 10;
        Write(dc, item.Name, 32, 5, w, 14, item.Opens ? Theme.Link : Theme.Fore);
        Write(dc, item.Detail, 32, 25, w, 12, Theme.Mute);
        Write(dc, Text.Size(item.Size), x, 5, right, 14, Theme.Fore, TextAlignment.Right);
        Write(dc, item.Share, x, 25, right, 12, Theme.Mute, TextAlignment.Right);
    }
}

// ---- App ----

sealed class Place
{
    public string Name;
    public bool Overview;
    public Kind Kind;
    public int Id, Skip;
}

sealed class MainWindow : Window
{
    const string Settings = @"HKEY_CURRENT_USER\Software\StorageTree";
    static readonly bool elevated = new WindowsPrincipal(WindowsIdentity.GetCurrent()).IsInRole(WindowsBuiltInRole.Administrator);
    readonly string home;
    readonly bool isSample;
    readonly Chart chart = new Chart();
    readonly ListBox list = new ListBox();
    readonly StackPanel crumbs = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(10, 0, 10, 0), ClipToBounds = true };
    readonly Button back = new Button { Content = "Back" }, rescan = new Button { Content = "Scan Again" }, denied = new Button { Margin = new Thickness(8, 0, 0, 0) };
    readonly RadioButton circle = new RadioButton { Content = "Circle", GroupName = "view" }, bars = new RadioButton { Content = "Bars", GroupName = "view", Margin = new Thickness(4, 0, 12, 0) };
    readonly TextBlock status = new TextBlock { FontSize = 16, TextAlignment = TextAlignment.Center, TextWrapping = TextWrapping.Wrap };
    readonly TextBlock detail = new TextBlock { TextAlignment = TextAlignment.Center, TextTrimming = TextTrimming.CharacterEllipsis, Margin = new Thickness(0, 12, 0, 0) };
    readonly ProgressBar progress = new ProgressBar { Height = 8, Width = 420, Maximum = 1, Margin = new Thickness(0, 14, 0, 0) };
    StackPanel message;
    Grid body;
    Func<Place, List<Item>> read;  // what is inside a place
    Tree tree;
    List<Place> trail = new List<Place>();
    List<Item> items = new List<Item>();
    int colored, litRow = -1;
    bool scanning;

    public MainWindow(string home, Func<Place, List<Item>> sample)
    {
        this.home = home;
        isSample = sample != null;
        Title = "StorageTree";
        Width = 1040; Height = 680; MinWidth = 760; MinHeight = 500;
        WindowStartupLocation = WindowStartupLocation.CenterScreen;
        FontFamily = new FontFamily("Segoe UI");
        FontSize = 13;
        Resources.MergedDictionaries.Add((ResourceDictionary)XamlReader.Parse(Theme.Styles));
        SetTheme(Theme.SystemIsDark());
        Content = Build();

        back.Click += (s, e) => GoBack();
        rescan.Click += (s, e) => StartScan();
        denied.Click += (s, e) => ShowDenied();
        circle.Checked += (s, e) => SetView(false);
        bars.Checked += (s, e) => SetView(true);
        chart.OnHover = i => Highlight(i < colored ? i : -1, i);
        chart.OnOpen = i => { if (i < colored) Open(i); else OpenRest(); };
        chart.OnBack = GoBack;
        list.MouseMove += (s, e) => { int i = RowUnder(e); Highlight(i, i < colored ? i : -1); };
        list.MouseLeave += (s, e) => Highlight(-1, -1);
        list.AddHandler(MouseLeftButtonUpEvent, new MouseButtonEventHandler((s, e) => Open(RowUnder(e))), true);
        list.ContextMenuOpening += (s, e) => { if (!FillMenu()) e.Handled = true; };
        PreviewKeyDown += OnKey;
        SourceInitialized += (s, e) => PaintTitleBar(this);
        UserPreferenceChangedEventHandler changed = (s, e) => Dispatcher.BeginInvoke(new Action(() => { SetTheme(Theme.SystemIsDark()); Show(false); }));
        if (!isSample) SystemEvents.UserPreferenceChanged += changed;
        Closed += (s, e) => SystemEvents.UserPreferenceChanged -= changed;

        object saved = Registry.GetValue(Settings, "Bars", 0);
        (!isSample && saved is int && (int)saved == 1 ? bars : circle).IsChecked = true;
        if (isSample) { read = sample; ShowResults(0); return; }
        Loaded += (s, e) =>
        {
            StartScan();
            if (Update.Current != "0.0" && !elevated) LookForUpdate(false);
        };
    }

    UIElement Build()
    {
        var top = new DockPanel { Margin = new Thickness(20, 14, 20, 14) };
        DockPanel.SetDock(back, Dock.Left);
        DockPanel.SetDock(rescan, Dock.Right);
        DockPanel.SetDock(bars, Dock.Right);
        DockPanel.SetDock(circle, Dock.Right);
        foreach (UIElement x in new UIElement[] { back, rescan, bars, circle, crumbs }) top.Children.Add(x);

        // Rows are made only for what is on screen, so a folder with many thousands of files opens at once.
        list.ItemTemplate = new DataTemplate { VisualTree = new FrameworkElementFactory(typeof(Row)) };
        VirtualizingPanel.SetScrollUnit(list, ScrollUnit.Pixel);
        VirtualizingPanel.SetVirtualizationMode(list, VirtualizationMode.Recycling);
        ScrollViewer.SetHorizontalScrollBarVisibility(list, ScrollBarVisibility.Disabled);
        list.Background = Brushes.Transparent;
        list.BorderThickness = new Thickness(0);
        list.HorizontalContentAlignment = HorizontalAlignment.Stretch;
        list.ContextMenu = new ContextMenu();
        AutomationProperties.SetName(list, "Contents, largest first");

        body = new Grid { Margin = new Thickness(20, 0, 20, 0) };
        body.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(42, GridUnitType.Star), MaxWidth = 480 });
        body.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(24) });
        body.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(58, GridUnitType.Star) });
        Grid.SetColumn(list, 2);
        body.Children.Add(chart);
        body.Children.Add(list);

        status.SetResourceReference(TextBlock.ForegroundProperty, "Fore");
        detail.SetResourceReference(TextBlock.ForegroundProperty, "Mute");
        message = new StackPanel { Width = 620, VerticalAlignment = VerticalAlignment.Center };
        message.Children.Add(status);
        message.Children.Add(progress);
        message.Children.Add(detail);
        var middle = new Grid();
        middle.Children.Add(body);
        middle.Children.Add(message);

        var help = new Button { Content = "How Sizes Are Measured", Margin = new Thickness(0, 0, 8, 0) };
        help.Click += (s, e) => MessageBox.Show(this,
            "Sizes are space used on disk, in the same units File Explorer uses. OneDrive files that are not downloaded count as zero, and scanning does not download them. "
            + "A file with several hard links, which Windows uses a lot for its own files, is counted once.\n\nOnly the disk Windows is on is scanned.", "How sizes are measured");
        var check = new Button { Content = "Check for Updates", Visibility = elevated ? Visibility.Collapsed : Visibility.Visible };
        check.Click += (s, e) => LookForUpdate(true);
        var bottom = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(20, 12, 20, 14) };
        foreach (UIElement x in new UIElement[] { help, check, denied }) bottom.Children.Add(x);

        var root = new DockPanel();
        root.SetResourceReference(Panel.BackgroundProperty, "Back");
        DockPanel.SetDock(top, Dock.Top);
        DockPanel.SetDock(bottom, Dock.Bottom);
        root.Children.Add(top);
        root.Children.Add(bottom);
        root.Children.Add(middle);
        return root;
    }

    public void SetTheme(bool dark)
    {
        Theme.Apply(dark, Resources);
        Background = Theme.Back;
        PaintTitleBar(this);
    }
    static void PaintTitleBar(Window window)
    {
        IntPtr handle = new WindowInteropHelper(window).Handle;
        int dark = Theme.Dark ? 1 : 0;
        if (handle != IntPtr.Zero) Native.DwmSetWindowAttribute(handle, 20, ref dark, 4);  // older Windows 10 ignores this
    }

    public void SetView(bool asBars)
    {
        if (!isSample) Registry.SetValue(Settings, "Bars", asBars ? 1 : 0);
        chart.AsBar = asBars;
        chart.Hover = -1;
        (asBars ? bars : circle).IsChecked = true;
        Show(false);
    }

    void OnKey(object sender, KeyEventArgs e)
    {
        bool ctrl = Keyboard.Modifiers == ModifierKeys.Control, alt = Keyboard.Modifiers == ModifierKeys.Alt;
        Key key = e.Key == Key.System ? e.SystemKey : e.Key;
        if (ctrl && key == Key.D1) SetView(false);
        else if (ctrl && key == Key.D2) SetView(true);
        else if (key == Key.F5 || (ctrl && key == Key.R)) StartScan();
        else if (key == Key.Back || (alt && key == Key.Left)) GoBack();
        else if (key == Key.Enter && list.IsKeyboardFocusWithin) Open(list.SelectedIndex);
        else return;
        e.Handled = true;
    }

    // ---- Scanning ----

    void ShowMessage(string title, string text)
    {
        message.Visibility = Visibility.Visible;
        foreach (UIElement x in new UIElement[] { body, crumbs, back, circle, bars, rescan, denied }) x.Visibility = Visibility.Hidden;
        status.Text = title;
        detail.Text = text;
    }

    void StartScan()
    {
        if (scanning || isSample) return;
        scanning = true;
        // Drop the old results first, so two trees are never in memory at once.
        tree = null;
        read = null;
        trail = new List<Place>();
        items = new List<Item>();
        list.ItemsSource = null;
        ShowMessage("Starting the scan", "");
        progress.Value = 0;
        progress.Visibility = Visibility.Visible;
        var thread = new Thread(() =>
        {
            try
            {
                var disk = new DriveInfo(Path.GetPathRoot(Environment.GetFolderPath(Environment.SpecialFolder.Windows)));
                double used = Math.Max(1, disk.TotalSize - disk.TotalFreeSpace);
                Tree done = Tree.OfThisPC((t, path) =>
                {
                    long files = t.Files, bytes = t.Bytes;
                    Dispatcher.BeginInvoke(new Action(() =>
                    {
                        if (!scanning) return;
                        status.Text = "Scanning: " + files.ToString("N0") + " files, " + Text.Size(bytes) + " so far";
                        detail.Text = path;
                        progress.Value = bytes / used;
                    }));
                });
                List<Item>[] groups = done.Categorize(home);
                List<Item> overview = done.Overview(groups);
                Dispatcher.BeginInvoke(new Action(() =>
                {
                    scanning = false;
                    tree = done;
                    read = p => p.Overview ? overview : p.Kind == Kind.Category ? groups[p.Id] : done.Children(p.Id);
                    ShowResults(done.Denied.Count);
                }));
            }
            catch (Exception e)
            {
                string problem = e.Message;
                Dispatcher.BeginInvoke(new Action(() =>
                {
                    scanning = false;
                    ShowMessage("The scan stopped", problem);
                    progress.Visibility = Visibility.Collapsed;
                    rescan.Visibility = Visibility.Visible;
                }));
            }
        });
        thread.IsBackground = true;  // closing the window ends the scan
        thread.Priority = ThreadPriority.BelowNormal;
        thread.Start();
    }

    void ShowResults(int unread)
    {
        message.Visibility = Visibility.Hidden;
        foreach (UIElement x in new UIElement[] { body, crumbs, back, circle, bars, rescan }) x.Visibility = Visibility.Visible;
        denied.Visibility = unread > 0 ? Visibility.Visible : Visibility.Hidden;
        denied.Content = unread.ToString("N0") + " Folders Could Not Be Read";
        Go(new List<Place> { new Place { Name = "This PC", Overview = true } });
        list.Focus();
    }

    void ShowDenied()
    {
        if (tree == null) return;
        string some = string.Join("\n", tree.Denied.Take(12).Select(i => tree.PathOf(i))) + (tree.Denied.Count > 12 ? "\n…" : "");
        string title = tree.Denied.Count.ToString("N0") + " folders could not be read";
        if (elevated) { MessageBox.Show(this, "Windows keeps these folders locked, even for administrators:\n\n" + some, title); return; }
        if (!Ask("Windows protects these folders:\n\n" + some + "\n\nReopen StorageTree as an administrator to include most of them? Windows will ask you to allow it.")) return;
        try
        {
            // Another account may be the administrator, so say whose files are "yours".
            Process.Start(new ProcessStartInfo(Assembly.GetExecutingAssembly().Location, "--home \"" + home.TrimEnd('\\') + "\"") { UseShellExecute = true, Verb = "runas" });
            Close();
        }
        catch (Win32Exception) { }  // declined
    }

    bool Ask(string text)
    {
        return MessageBox.Show(this, text, "StorageTree", MessageBoxButton.OKCancel, MessageBoxImage.Warning, MessageBoxResult.Cancel) == MessageBoxResult.OK;
    }

    // ---- Browsing ----

    void Go(List<Place> to)
    {
        if (read == null) return;
        trail = to;
        Place here = to[to.Count - 1];
        Highlight(-1, -1);
        items = read(here).Skip(here.Skip).ToList();
        Show(true);
    }

    /// Puts the current place on screen.
    void Show(bool moved)
    {
        if (trail.Count == 0) return;
        Place here = trail[trail.Count - 1];
        long total = items.Sum(x => x.Size);

        // Colour the biggest items; fold the rest into one slice that can be opened too.
        var slices = new List<Slice>();
        int used = 0;
        foreach (Item x in items)
        {
            if (x.Kind == Kind.Free || x.Kind == Kind.Gap)
            {
                bool free = x.Kind == Kind.Free;
                slices.Add(new Slice { Name = x.Name, Size = x.Size, Color = free ? Theme.Free : Theme.Rest, LabelColor = free ? Theme.Fore : Brushes.White });
                continue;
            }
            if (used >= Theme.Palette.Length || x.Size == 0 || (!here.Overview && used > 0 && x.Size < total * 0.005)) break;
            slices.Add(new Slice { Name = x.Name, Size = x.Size, Color = Theme.Palette[used], LabelColor = used == 3 ? Brushes.Black : Brushes.White, Opens = x.Opens });
            used++;
        }
        colored = slices.Count;
        int restCount = items.Count - colored;
        long restSize = items.Skip(colored).Sum(x => x.Size);
        if (restCount == 1 && restSize > 0)
        {
            Item x = items[colored++];
            slices.Add(new Slice { Name = x.Name, Size = x.Size, Color = Theme.Rest, LabelColor = Brushes.White, Opens = x.Opens });
        }
        else if (restSize > 0) slices.Add(new Slice { Name = restCount.ToString("N0") + " smaller items", Size = restSize, Color = Theme.Rest, LabelColor = Brushes.White, Opens = true });

        chart.Slices = slices;
        chart.Total = total;
        chart.Title = here.Name;
        chart.CanGoBack = trail.Count > 1;
        chart.InvalidateVisual();
        for (int i = 0; i < items.Count; i++)
        {
            items[i].Index = i;
            items[i].Share = Text.Percent(items[i].Size, total);
            items[i].Color = i < colored ? slices[i].Color : Theme.Rest;
            items[i].Lit = false;
        }
        int selected = moved ? -1 : list.SelectedIndex;
        list.ItemsSource = null;
        list.ItemsSource = items;
        list.SelectedIndex = selected;
        if (moved && items.Count > 0) list.ScrollIntoView(items[0]);
        back.IsEnabled = trail.Count > 1;
        FillCrumbs();
    }

    void FillCrumbs()
    {
        crumbs.Children.Clear();
        for (int i = 0; i < trail.Count; i++)
        {
            int depth = i + 1;
            if (i > 0) crumbs.Children.Add(new TextBlock { Text = "›", Foreground = Theme.Mute, VerticalAlignment = VerticalAlignment.Center });
            var b = new Button { Content = new TextBlock { Text = trail[i].Name }, BorderThickness = new Thickness(0), Padding = new Thickness(6, 5, 6, 5) };
            b.Click += (s, e) => { if (depth < trail.Count) Go(trail.Take(depth).ToList()); };
            crumbs.Children.Add(b);
        }
    }

    void Enter(Place place) { Go(trail.Concat(new[] { place }).ToList()); }
    public void Open(string name) { Open(items.FindIndex(x => x.Name == name)); }
    void Open(int row)
    {
        if (row >= 0 && row < items.Count && items[row].Opens) Enter(new Place { Name = items[row].Name, Kind = items[row].Kind, Id = items[row].Id });
    }
    void OpenRest()
    {
        Place here = trail[trail.Count - 1];
        Enter(new Place { Name = "Smaller items", Overview = here.Overview, Kind = here.Kind, Id = here.Id, Skip = here.Skip + colored });
    }
    void GoBack() { if (trail.Count > 1) Go(trail.Take(trail.Count - 1).ToList()); }

    static int RowUnder(RoutedEventArgs e)
    {
        var row = e.OriginalSource as Row;
        return row == null || row.Item == null ? -1 : row.Item.Index;
    }

    void Light(int i, bool on)
    {
        if (i < 0 || i >= items.Count) return;
        items[i].Lit = on;
        // Only rows on screen exist; the row sits inside its holder's border and presenter.
        DependencyObject x = list.ItemContainerGenerator.ContainerFromIndex(i);
        while (x != null && !(x is Row)) x = VisualTreeHelper.GetChildrenCount(x) > 0 ? VisualTreeHelper.GetChild(x, 0) : null;
        if (x != null) ((Row)x).InvalidateVisual();
    }
    void Highlight(int row, int slice)
    {
        if (chart.Hover != slice) { chart.Hover = slice; chart.InvalidateVisual(); }
        if (row == litRow) return;
        Light(litRow, false);
        Light(row, true);
        litRow = row;
    }

    bool FillMenu()
    {
        int i = list.SelectedIndex;
        string path = i >= 0 && i < items.Count ? items[i].RealPath : null;
        if (path == null) return false;
        var reveal = new MenuItem { Header = "Show in File Explorer" };
        reveal.Click += (s, e) => Process.Start("explorer.exe", "/select,\"" + path + "\"");
        var copy = new MenuItem { Header = "Copy Path" };
        copy.Click += (s, e) => { try { Clipboard.SetText(path); } catch (ExternalException) { } };  // another app is using the clipboard
        list.ContextMenu.Items.Clear();
        list.ContextMenu.Items.Add(reveal);
        list.ContextMenu.Items.Add(copy);
        return true;
    }

    // ---- Updating ----

    /// Runs each time the app opens. Unless you asked, it says nothing when there is no news or no connection.
    async void LookForUpdate(bool asked)
    {
        Update update = null;
        string problem = null;
        try { update = await Update.Find(Update.Feed); }
        catch (Exception e) { problem = e.Message; }  // C# 5 cannot await or show windows neatly from here
        if (!IsLoaded) return;
        if (update == null)
        {
            if (asked) MessageBox.Show(this, problem == null ? "StorageTree is up to date. You have version " + Update.Current + "." : "Could not check for updates.\n\n" + problem, "StorageTree");
            return;
        }
        if (!UpdateDialog(update.Version).ShowDialog().GetValueOrDefault()) return;
        Title = "StorageTree: downloading update…";
        try { await update.Install(); }
        catch (Exception e) { problem = e.Message; }
        Title = "StorageTree";
        if (problem == null) { Application.Current.Shutdown(); return; }
        if (IsLoaded && Ask("StorageTree could not be updated. " + problem + "\n\nYour current version still works. Open the download page to get the new one yourself?")) Process.Start(Update.DownloadPage);
    }

    public Window UpdateDialog(string version)
    {
        var install = new Button { Content = "Install and Restart", IsDefault = true };
        var skip = new Button { Content = "Skip for Now", IsCancel = true, Margin = new Thickness(8, 0, 0, 0) };
        var buttons = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right, Margin = new Thickness(0, 20, 0, 0) };
        buttons.Children.Add(install);
        buttons.Children.Add(skip);
        var body = new StackPanel { Margin = new Thickness(24, 20, 24, 20), Width = 380 };
        body.Children.Add(new TextBlock { Text = "StorageTree " + version + " is available", FontSize = 18, FontWeight = FontWeights.SemiBold, Foreground = Theme.Fore });
        body.Children.Add(new TextBlock { Text = "You have version " + Update.Current + ". StorageTree will download the new version and reopen.", TextWrapping = TextWrapping.Wrap, Foreground = Theme.Mute, Margin = new Thickness(0, 8, 0, 0) });
        body.Children.Add(buttons);
        var dialog = new Window
        {
            Owner = this, Title = "StorageTree Update", Content = body, Background = Theme.Back, FontFamily = FontFamily, FontSize = FontSize,
            SizeToContent = SizeToContent.WidthAndHeight, ResizeMode = ResizeMode.NoResize, ShowInTaskbar = false, WindowStartupLocation = WindowStartupLocation.CenterOwner
        };
        dialog.Resources.MergedDictionaries.Add(Resources);
        dialog.SourceInitialized += (s, e) => PaintTitleBar(dialog);
        install.Click += (s, e) => dialog.DialogResult = true;
        return dialog;
    }
}

// ---- Self-check and pictures ----

static class Program
{
    static void Check(bool ok, string what) { if (!ok) throw new Exception("FAILED: " + what); }

    static void Test()
    {
        Check(Text.Size(1536L << 20) == "1.5 GB" && Text.Size(512) == "512 bytes", "size text");
        Check(Update.IsNewer("1.10", "1.9") && Update.IsNewer("2.0", "1.9.9") && Update.IsNewer("1.0.1", "1.0"), "newer version");
        Check(!Update.IsNewer("1.0", "1.0.0") && !Update.IsNewer("1.0", "1.1") && !Update.IsNewer("", "0.0"), "not a newer version");
        string release = @"{'tag_name':'v1.2','assets':[{'name':'x','browser_download_url':'https://e.com/x'},{'name':'StorageTree-Setup.exe','browser_download_url':'https://e.com/z','digest':'sha256:ab'}]}".Replace('\'', '"');
        Update found = Update.Parse(release);
        Check(found.Version == "1.2" && found.File == "https://e.com/z" && found.Sha256 == "ab", "release details");
        bool refused = false;
        try { Update.Parse(release.Replace("sha256:ab", "")); } catch (Exception) { refused = true; }
        Check(refused, "a download without a checksum was accepted");
        var chart = new Chart { Total = 100, AsBar = true };
        foreach (int n in new[] { 60, 40 }) chart.Slices.Add(new Slice { Name = "", Size = n });
        chart.Measure(new Size(400, 400));
        chart.Arrange(new Rect(0, 0, 400, 400));
        Check(chart.Find(new Point(5, 70)).Slice == 0 && chart.Find(new Point(5, 115)).Slice == 1, "bar hit test");
        Check(chart.Find(new Point(5, 10)).Slice == -1 && chart.Find(new Point(5, 300)).Slice == -1, "bar hit outside rows");
        chart.AsBar = false;
        Check(chart.Find(new Point(350, 200)).Slice == 0 && chart.Find(new Point(50, 190)).Slice == 1 && chart.Find(new Point(200, 200)).InHole, "circle hit test");

        string root = Path.Combine(Path.GetTempPath(), "storagetree-" + Guid.NewGuid());
        Action<string, int> put = (path, kb) =>
        {
            string full = Path.Combine(root, path);
            Directory.CreateDirectory(Path.GetDirectoryName(full));
            var data = new byte[kb * 1024];
            new Random(kb).NextBytes(data);
            File.WriteAllBytes(full, data);
        };
        try
        {
            put(@"Program Files\A\bin", 64); put(@"Users\me\AppData\Local\Programs\B\b.exe", 32); put(@"Games\g", 16); put(@"Users\me\Documents\a\b\deep", 128);
            put(@"Users\me\Pictures\p", 8); put(@"Users\me\.cargo\c", 40); put(@"Users\me\AppData\Local\Cache\x", 24); put(@"ProgramData\y", 12);
            put(@"Windows\w", 20); put(@"pagefile.sys", 4); put(@"Users\you\z", 8); put(@"Users\me\Documents\ünï\e", 0);
            string home = root + @"\Users\me", docs = home + @"\Documents", deep = docs + @"\a\b\deep";
            Check(Native.CreateHardLink(docs + @"\hard", deep, IntPtr.Zero) && Native.CreateHardLink(docs + @"\hard2", deep, IntPtr.Zero), "make hard links");
            // A junction back to the top must not be followed.
            Process link = Process.Start(new ProcessStartInfo("cmd.exe", "/c mklink /J \"" + home + "\\loop\" \"" + root + "\"") { UseShellExecute = false, CreateNoWindow = true });
            link.WaitForExit();
            Check(link.ExitCode == 0, "make a junction");

            var t = new Tree();
            t.Scan(root);
            List<Item>[] groups = t.Categorize(home);
            string kb = string.Join(" ", groups.Select(g => g.Sum(x => x.Size) / 1024));
            Check(kb == "96 144 8 40 36 24 8", "category sizes " + kb);
            Check(t.Overview(groups).Sum(x => x.Size) == t.SizeOf(0), "categories must cover every byte once");
            int d = t.Find(docs);
            Check(d >= 0 && t.PathOf(d) == docs, "path round trip");
            Check(t.Children(d).Sum(x => x.Size) == 128 * 1024, "hard link counted twice");
            Check(t.Find(docs + @"\ünï") >= 0, "non-ASCII folder name");
            Check(t.Find(home + @"\loop") < 0, "followed a junction");
            Directory.Delete(docs + @"\ünï", true);
            Check(t.Children(d).All(x => x.Name != "ünï"), "deleted folder still listed");
            bool failed = false;
            try { new Tree().Scan(root + @"\missing"); } catch (Win32Exception) { failed = true; }
            Check(failed, "a missing folder was scanned");
        }
        finally
        {
            if (Directory.Exists(root + @"\Users\me\loop")) Directory.Delete(root + @"\Users\me\loop");  // the link only, not what it points to
            if (Directory.Exists(root)) Directory.Delete(root, true);
        }
        Console.WriteLine("ok");
    }

    static void ScanAsText(string home)
    {
        Stopwatch clock = Stopwatch.StartNew();
        Tree t = Tree.OfThisPC((tree, path) => { });
        List<Item> overview = t.Overview(t.Categorize(home));
        foreach (Item x in overview) Console.WriteLine(Text.Size(x.Size) + "\t" + x.Name);
        Console.WriteLine(t.Files + " files, " + t.Count + " folders, " + t.Denied.Count + " unreadable, " + Text.Size(t.Bytes) + " of " + Text.Size(t.Total - t.Free) + " in use, " + clock.Elapsed.TotalSeconds.ToString("0") + " seconds");
    }

    /// Made-up sizes, so that the pictures do not show what anyone really has.
    static List<Item> Sample(Place place)
    {
        string[] names;
        int[] mb;
        if (place.Overview)
        {
            mb = new[] { 142000, 96000, 121000, 48000, 87000, 61000, 9000 };
            var all = mb.Select((n, i) => new Item { Name = Tree.Categories[i, 0], Detail = Tree.Categories[i, 1], Size = (long)n << 20, Kind = Kind.Category, Id = i }).ToList();
            all.Add(new Item { Name = "Could not be read", Detail = "Protected folders, restore points and the disk's own records", Size = 14000L << 20, Kind = Kind.Gap });
            all.Add(new Item { Name = "Free space", Detail = "Available on this disk", Size = 375000L << 20, Kind = Kind.Free });
            return all.OrderByDescending(x => x.Size).ToList();
        }
        names = new[] { "Browser", "Chat", "Music Player", "Photo Editor", "Notes", "Game Launcher", "Mail", "Calendar", "Video Calls", "Maps" };
        mb = new[] { 24800, 17300, 13900, 11200, 6900, 5400, 3100, 2000, 1500, 900 };
        return names.Select((n, i) => new Item { Name = n, Detail = @"C:\Users\me\AppData\Local\" + n, Size = (long)mb[i] << 20, Kind = Kind.Folder, Id = i }).ToList();
    }

    static void Screenshots(string folder)
    {
        Directory.CreateDirectory(folder);
        var window = new MainWindow("", Sample);
        window.Show();
        Action<string, Window> picture = (name, of) =>
        {
            of.Dispatcher.Invoke(new Action(() => { }), DispatcherPriority.ApplicationIdle);
            var root = (FrameworkElement)of.Content;
            var area = new Rect(0, 0, root.ActualWidth + root.Margin.Left + root.Margin.Right, root.ActualHeight + root.Margin.Top + root.Margin.Bottom);
            var image = new RenderTargetBitmap((int)area.Width * 2, (int)area.Height * 2, 192, 192, PixelFormats.Pbgra32);
            var back = new DrawingVisual();
            using (DrawingContext dc = back.RenderOpen()) dc.DrawRectangle(of.Background, null, area);
            image.Render(back);
            image.Render(root);
            var png = new PngBitmapEncoder();
            png.Frames.Add(BitmapFrame.Create(image));
            using (FileStream file = File.Create(Path.Combine(folder, name + ".png"))) png.Save(file);
        };
        Action<string, bool, bool> save = (name, asBar, dark) =>
        {
            window.SetTheme(dark);
            window.SetView(asBar);
            picture(name, window);
        };
        save("windows-circle", false, false);
        save("windows-bars", true, false);
        save("windows-bars-dark", true, true);
        window.Open("App data");
        save("windows-folder", false, false);
        Window dialog = window.UpdateDialog("99.0");
        dialog.Show();
        picture("windows-update", dialog);
        dialog.Close();
        window.Close();
    }

    /// Tells the setup and the uninstaller (AppMutex in setup.iss) that StorageTree is running.
    public static Mutex Running;

    [STAThread]
    static int Main(string[] args)
    {
        Running = new Mutex(false, "StorageTree.Running");
        string home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        // As an administrator, ask to read folders the way backup programs do. Has no effect otherwise.
        byte was;
        Native.RtlAdjustPrivilege(17, true, false, out was);
        if (args.Length == 0 || (args[0] == "--home" && args.Length > 1))
        {
            new Application().Run(new MainWindow(args.Length > 1 ? args[1] : home, null));
            return 0;
        }
        try
        {
            if (args[0] == "--test") Test();
            else if (args[0] == "--scan") ScanAsText(home);
            else if (args[0] == "--screenshots" && args.Length > 1) Screenshots(args[1]);
            else if (args[0] == "--update")
            {
                Update update = Update.Find(args.Length > 1 ? args[1] : Update.Feed).GetAwaiter().GetResult();  // another feed can be named, for testing
                if (update != null) update.Install().GetAwaiter().GetResult();
                Console.WriteLine(update == null ? "Up to date (" + Update.Current + ")" : "Updating from " + Update.Current + " to " + update.Version);
            }
            else { Console.WriteLine("Usage: StorageTree.exe [--test | --scan | --screenshots <folder> | --update]"); return 2; }
            return 0;
        }
        catch (Exception e) { Console.WriteLine(e); return 1; }
    }
}
