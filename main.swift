// StorageTree: scan this Mac and browse disk usage as a circle or as bars.
//
// Build:       ./build.sh
// Self-check:  ~/Applications/StorageTree.app/Contents/MacOS/StorageTree --test
// Text only:   ... --scan
//
// Update now:  ... --update   (what "Install and Restart" does, without asking)
//
// Read-only: your files are never deleted, moved or sent anywhere. The only thing it contacts is GitHub, to look for a newer version.
import AppKit
import CryptoKit

let dataVolume = "/System/Volumes/Data"  // the writable volume; everything of yours lives here
// Folders on the data volume that macOS also shows at the normal location (firmlinks).
let firmlinks = ["/Applications", "/Library", "/Users", "/private", "/opt", "/cores", "/Volumes", "/usr/local"]

/// The path as Finder and Terminal show it.
func show(_ path: String) -> String {
    guard path.hasPrefix(dataVolume + "/") else { return path }
    let short = String(path.dropFirst(dataVolume.count))
    return firmlinks.contains { short == $0 || short.hasPrefix($0 + "/") } ? short : path
}

func sizeText(_ bytes: Int64) -> String {
    let units = ["bytes", "KB", "MB", "GB", "TB"]
    var b = Double(bytes), i = 0
    while b >= 999.5 && i < 4 { b /= 1000; i += 1 }
    return String(format: i > 1 && b < 100 ? "%.1f " : "%.0f ", b) + units[i]
}

func percentText(_ n: Int64, _ total: Int64) -> String {
    let p = total > 0 ? Double(n) / Double(total) * 100 : 0
    return p > 0 && p < 0.1 ? "<0.1%" : String(format: "%.1f%%", p)
}

// MARK: - Scan

struct Entry {
    let name: UnsafeRawBufferPointer  // only valid inside the callback
    let isDir, isMount: Bool
    let device: Int32
    let inode: UInt64
    let links: UInt32
    let size: Int64
}

let bulkSize = 128 * 1024

/// Reads a folder's entries with their metadata in bulk, so there is no stat call per file.
/// Returns 0 or an errno.
func readFolder(_ fd: Int32, _ buffer: UnsafeMutableRawPointer, _ body: (Entry) -> Void) -> Int32 {
    var want = attrlist()
    want.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
    want.commonattr = attrgroup_t(bitPattern: ATTR_CMN_NAME | ATTR_CMN_DEVID | ATTR_CMN_OBJTYPE | ATTR_CMN_FILEID | ATTR_CMN_ERROR)
        | attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
    want.dirattr = attrgroup_t(ATTR_DIR_MOUNTSTATUS)
    want.fileattr = attrgroup_t(ATTR_FILE_LINKCOUNT | ATTR_FILE_ALLOCSIZE)
    while true {
        let n = getattrlistbulk(fd, &want, buffer, bulkSize, 0)
        if n == 0 { return 0 }
        if n < 0 {
            if errno == EINTR { continue }
            return errno
        }
        var entry = UnsafeRawPointer(buffer)
        for _ in 0..<n {
            let got = entry.loadUnaligned(fromByteOffset: 4, as: attribute_set_t.self)
            var p = entry + 4 + MemoryLayout<attribute_set_t>.size
            // Fields arrive in this fixed order, and only when the matching bit is set.
            func next<T>(_ bits: attrgroup_t, _ bit: Int32, _ zero: T) -> T {
                guard bits & attrgroup_t(bitPattern: bit) != 0 else { return zero }
                defer { p += MemoryLayout<T>.size }
                return p.loadUnaligned(as: T.self)
            }
            let error = next(got.commonattr, ATTR_CMN_ERROR, UInt32(0))
            let nameAt = p
            let ref = next(got.commonattr, ATTR_CMN_NAME, attrreference_t())
            let device = next(got.commonattr, ATTR_CMN_DEVID, Int32(0))
            let type = next(got.commonattr, ATTR_CMN_OBJTYPE, UInt32(0))
            let inode = next(got.commonattr, ATTR_CMN_FILEID, UInt64(0))
            let mount = next(got.dirattr, ATTR_DIR_MOUNTSTATUS, UInt32(0))
            let links = next(got.fileattr, ATTR_FILE_LINKCOUNT, UInt32(1))
            let size = next(got.fileattr, ATTR_FILE_ALLOCSIZE, Int64(0))
            if error == 0 && ref.attr_length > 1 {
                body(Entry(name: UnsafeRawBufferPointer(start: nameAt + Int(ref.attr_dataoffset), count: Int(ref.attr_length) - 1),
                           isDir: type == VDIR.rawValue, isMount: mount & UInt32(DIR_MNTSTATUS_MNTPOINT) != 0,
                           device: device, inode: inode, links: links, size: size))
            }
            entry += Int(entry.loadUnaligned(as: UInt32.self))
        }
    }
}

/// An append-only array in reserved address space. Memory is used only as items arrive, so it never
/// has to grow by copying, and all of it goes back to macOS when it is dropped.
final class Pages<T> {
    private let base: UnsafeMutablePointer<T>, bytes: Int
    private(set) var count = 0
    init(capacity: Int) {
        bytes = capacity * MemoryLayout<T>.stride
        let p = mmap(nil, bytes, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE | MAP_NORESERVE, -1, 0)
        guard let p, p != MAP_FAILED else { fatalError("Could not reserve address space") }
        base = p.bindMemory(to: T.self, capacity: capacity)
    }
    deinit { munmap(base, bytes) }
    subscript(i: Int) -> T {
        get { precondition(i >= 0 && i < count); return base[i] }
        _modify { precondition(i >= 0 && i < count); yield &base[i] }
    }
    subscript(r: Range<Int>) -> UnsafeBufferPointer<T> {
        precondition(r.lowerBound >= 0 && r.upperBound <= count)
        return UnsafeBufferPointer(start: base + r.lowerBound, count: r.count)
    }
    func append(_ item: T) {
        precondition((count + 1) * MemoryLayout<T>.stride <= bytes)
        base[count] = item
        count += 1
    }
    func append<C: Collection>(contentsOf items: C) where C.Element == T {
        precondition((count + items.count) * MemoryLayout<T>.stride <= bytes)
        count += UnsafeMutableBufferPointer(start: base + count, count: items.count).update(fromContentsOf: items)
    }
}

/// Every folder on the disk in 24 bytes plus its name. Files are not kept: they are read again when a folder is opened.
final class Tree {
    struct Folder {
        var size: Int64    // bytes on disk, including everything inside
        let parent: Int32
        var first: Int32 = 0, count: Int32 = 0  // subfolders sit next to each other in `folders`
        let name: UInt32   // where the name starts in `names`; it ends where the next one starts
    }
    // ponytail: fixed limits of 100 million folders and 4 GB of names; raise the Int32/UInt32 fields to go further.
    let folders = Pages<Folder>(capacity: 100_000_000)
    private let names = Pages<UInt8>(capacity: Int(UInt32.max))
    private var links: [UInt64: Int32] = [:]  // hard-linked file -> the one folder its bytes count in
    private(set) var denied: [Int32] = []
    private(set) var files = 0, bytes: Int64 = 0
    var volumes: Volumes?

    /// Runs on one background thread. `progress` is called there about twice a second.
    func scan(_ root: String, progress: (String) -> Void = { _ in }) throws {
        var info = stat()
        guard lstat(root, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bulkSize, alignment: 16)
        defer { buffer.deallocate() }
        folders.append(Folder(size: 0, parent: -1, name: 0))
        names.append(contentsOf: root.utf8)

        // The folder list doubles as the work queue: new folders are added at the end.
        var i = 0, lastReport = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        while i < folders.count {
            defer { i += 1 }
            if i & 255 == 0 {
                let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                if now - lastReport > 500_000_000 { lastReport = now; progress(path(i)) }
            }
            var own: Int64 = 0
            let first = folders.count
            let error = open(i) { fd in
                readFolder(fd, buffer) { e in
                    if e.isDir {
                        guard !e.isMount && e.device == info.st_dev else { return }  // stay off external and network disks
                        folders.append(Folder(size: 0, parent: Int32(i), name: UInt32(names.count)))
                        names.append(contentsOf: e.name)
                        return
                    }
                    files += 1
                    if e.links > 1 {
                        if links[e.inode] != nil { return }
                        links[e.inode] = Int32(i)
                    }
                    own += e.size
                }
            }
            folders[i].size = own
            folders[i].first = Int32(first)
            folders[i].count = Int32(folders.count - first)
            bytes += own
            // Vanished mid-scan, or a cloud-only folder that is not on this disk: nothing to report.
            if error != 0 && error != ENOENT && error != EDEADLK { denied.append(Int32(i)) }
        }
        // Parents always precede children, so one reverse pass rolls sizes up.
        for i in stride(from: folders.count - 1, to: 0, by: -1) {
            folders[Int(folders[i].parent)].size += folders[i].size
        }
    }

    private func open(_ i: Int, _ body: (Int32) -> Int32) -> Int32 {
        let path = path(i)
        var fd: Int32 = -1
        for _ in 0..<10 {  // some protected folders interrupt the first attempt
            fd = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if fd >= 0 || errno != EINTR { break }
        }
        guard fd >= 0 else { return errno }
        defer { close(fd) }
        return body(fd)
    }

    private func nameBytes(_ i: Int) -> UnsafeBufferPointer<UInt8> {
        names[Int(folders[i].name)..<(i + 1 < folders.count ? Int(folders[i + 1].name) : names.count)]
    }
    func name(_ i: Int) -> String { String(decoding: nameBytes(i), as: UTF8.self) }

    func path(_ i: Int) -> String {
        var length = -1, j = i
        while j >= 0 { length += nameBytes(j).count + 1; j = Int(folders[j].parent) }
        return String(unsafeUninitializedCapacity: length) { out in
            var end = length, j = i
            while j >= 0 {
                let part = nameBytes(j)
                end -= part.count
                _ = out[end...].update(fromContentsOf: part)
                if end > 0 { end -= 1; out[end] = UInt8(ascii: "/") }
                j = Int(folders[j].parent)
            }
            return length
        }
    }

    func subfolders(_ i: Int) -> Range<Int> { Int(folders[i].first)..<Int(folders[i].first + folders[i].count) }

    func find(_ path: String) -> Int? {
        var i = 0
        for part in path.dropFirst(name(0).count).split(separator: "/") {
            guard let next = subfolders(i).first(where: { name($0) == part }) else { return nil }
            i = next
        }
        return i
    }

    /// Everything directly inside a scanned folder, largest first.
    func children(_ i: Int?) -> [Item] {
        guard let i else { return [] }
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bulkSize, alignment: 16)
        defer { buffer.deallocate() }
        var out: [Item] = [], seen = Set<UInt64>()
        _ = open(i) { fd in
            for f in subfolders(i) where faccessat(fd, name(f), F_OK, AT_SYMLINK_NOFOLLOW) == 0 || errno != ENOENT {
                out.append(Item(name: name(f), size: folders[f].size, kind: .folder(f)))
            }
            return readFolder(fd, buffer) { e in
                if e.isDir { return }
                var size = e.size
                if e.links > 1, let owner = links[e.inode], owner != i || !seen.insert(e.inode).inserted { size = 0 }
                out.append(Item(name: String(decoding: e.name, as: UTF8.self), size: size, kind: .file(in: i)))
            }
        }
        return out.sorted { $0.size > $1.size }
    }
}

struct Item {
    enum Kind: Equatable {
        case folder(Int), file(in: Int), category(Int), other(String), gap, free
    }
    let name: String
    let size: Int64
    let kind: Kind

    var opens: Bool {
        switch kind { case .folder, .category: true; default: false }
    }
    func realPath(_ tree: Tree) -> String? {
        switch kind {
        case .folder(let i): tree.path(i)
        case .file(let i): tree.path(i) + "/" + name
        default: nil
        }
    }
    func path(_ tree: Tree) -> String {
        switch kind {
        case .category(let c): categories[c].place
        case .other(let text): text
        case .gap: "Protected folders and snapshots"
        case .free: "Available on this disk"
        default: show(realPath(tree)!)
        }
    }
}

// MARK: - Volumes and categories

struct Volumes {
    var total: Int64 = 0, free: Int64 = 0
    var used: [String: Int64] = [:]  // mount path -> bytes

    /// Volumes that share the startup disk's APFS container.
    init?() {
        var list: UnsafeMutablePointer<statfs>?
        let rows = Int(getmntinfo(&list, MNT_NOWAIT))
        func text<T>(_ field: T) -> String {
            withUnsafeBytes(of: field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
        let mounts = (0..<rows).map { (device: text(list![$0].f_mntfromname), path: text(list![$0].f_mntonname), fs: list![$0]) }
        guard let data = mounts.first(where: { $0.path == dataVolume }), let s = data.device.lastIndex(of: "s") else { return nil }
        total = Int64(data.fs.f_blocks) * Int64(data.fs.f_bsize)
        free = Int64(data.fs.f_bavail) * Int64(data.fs.f_bsize)
        // One volume can be mounted twice (disk3s1 and its snapshot disk3s1s1); keep the shortest mount path.
        var seen = Set<Substring>()
        for m in mounts.sorted(by: { $0.path.utf8.count < $1.path.utf8.count }) where m.device.hasPrefix(data.device[...s]) {
            guard seen.insert(m.device.dropFirst(data.device[...s].count).prefix { $0 != "s" }).inserted else { continue }
            var want = attrlist(), reply = (UInt32(0), UInt32(0), UInt32(0))
            want.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
            want.volattr = attrgroup_t(bitPattern: Int32(bitPattern: UInt32(ATTR_VOL_INFO))) | attrgroup_t(ATTR_VOL_SPACEUSED)
            if getattrlist(m.path, &want, &reply, MemoryLayout.size(ofValue: reply), 0) == 0 {
                used[m.path] = Int64(reply.1) | Int64(reply.2) << 32
            }
        }
    }
}

let volumeNames = ["/": "macOS", "/System/Volumes/VM": "Swap and sleep memory",
                   "/System/Volumes/Preboot": "Startup files", "/System/Volumes/Update": "macOS updates"]

let categories: [(name: String, place: String)] = [
    ("Applications", "/Applications, ~/Applications"),
    ("Files and folders", "~ (Desktop, Documents, Downloads and more)"),
    ("Photos, video and music", "~/Pictures, ~/Movies, ~/Music"),
    ("Developer tools", "~/.*, ~/go, ~/Library/Developer, /Library/Developer, /opt, /usr/local"),
    ("App data", "~/Library"),
    ("macOS and system", "/, /System, /Library, /private"),
    ("Other users", "/Users"),
]

extension Tree {
    /// Splits the disk so that every scanned byte lands in exactly one category.
    func categorize(home: String) -> [[Item]] {
        let (apps, own, media, dev, appData, system, others) = (0, 1, 2, 3, 4, 5, 6)
        var out = [[Item]](repeating: [], count: categories.count)
        for top in children(0) {
            guard case .folder(let i) = top.kind else { out[system].append(top); continue }
            switch top.name {
            case "Applications": out[apps] += children(i)
            case "Library": for c in children(i) { out[c.name == "Developer" ? dev : system].append(c) }
            case "opt", "usr": out[dev].append(top)
            case "Users": break
            default: out[system].append(top)
            }
        }
        let homeIndex = find(home)
        for user in children(find(name(0) + "/Users")) where homeIndex.map({ user.kind != .folder($0) }) ?? true {
            out[others].append(user)
        }
        for c in children(homeIndex) {
            if case .folder(let i) = c.kind, c.name == "Library" {
                for x in children(i) { out[x.name == "Developer" ? dev : appData].append(x) }
            } else if case .folder(let i) = c.kind, c.name == "Applications" {
                out[apps] += children(i)
            } else if ["Pictures", "Movies", "Music"].contains(c.name) {
                out[media].append(c)
            } else if c.name == "go" || (c.name.hasPrefix(".") && c.name != ".Trash") {
                out[dev].append(c)
            } else {
                out[own].append(c)
            }
        }
        if let v = volumes {
            for (mount, size) in v.used where mount != dataVolume {
                out[system].append(Item(name: volumeNames[mount] ?? (mount as NSString).lastPathComponent, size: size, kind: .other(mount)))
            }
            let hidden = v.total - v.free - v.used.values.reduce(0, +)
            if hidden > 0 {
                out[system].append(Item(name: "Recovery and disk overhead", size: hidden, kind: .other("Not mounted, so it has no path")))
            }
        }
        return out.map { $0.sorted { $0.size > $1.size } }
    }

    func overview(_ groups: [[Item]]) -> [Item] {
        var out = groups.indices.filter { !groups[$0].isEmpty }.map {
            Item(name: categories[$0].name, size: groups[$0].reduce(0) { $0 + $1.size }, kind: .category($0))
        }
        if let v = volumes {
            let missing = (v.used[dataVolume] ?? 0) - folders[0].size
            if missing > 0 { out.append(Item(name: "Could not be read", size: missing, kind: .gap)) }
            out.append(Item(name: "Free space", size: v.free, kind: .free))
        }
        return out.sorted { $0.size > $1.size }
    }
}

// MARK: - Updates

let updateFeed = URL(string: "https://api.github.com/repos/brandonchanfennimore/StorageTree/releases/latest")!
let downloadPage = URL(string: "https://github.com/brandonchanfennimore/StorageTree/releases/latest")!
var appVersion: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0" }

struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

func isNewer(_ a: String, than b: String) -> Bool {
    func parts(_ s: String) -> [Int] { (s.split(separator: ".").map { Int($0) ?? 0 } + [0, 0, 0]).prefix(3).map { $0 } }
    return parts(b).lexicographicallyPrecedes(parts(a))
}

struct Update {
    let version: String, file: URL, sha256: String

    /// Reads GitHub's description of a release.
    init(release: Data) throws {
        struct Release: Decodable {
            struct Asset: Decodable { let name: String, browser_download_url: URL, digest: String? }
            let tag_name: String, assets: [Asset]
        }
        let r = try JSONDecoder().decode(Release.self, from: release)
        guard let a = r.assets.first(where: { $0.name == "StorageTree-mac.zip" }), let digest = a.digest, digest.hasPrefix("sha256:") else {
            throw Failure("The latest release has no download for the Mac.")
        }
        (version, file, sha256) = (r.tag_name.hasPrefix("v") ? String(r.tag_name.dropFirst()) : r.tag_name, a.browser_download_url, String(digest.dropFirst(7)))
    }

    /// The newest release, or nil when this copy is up to date.
    static func find(_ feed: URL = updateFeed) async throws -> Update? {
        let (data, response) = try await URLSession.shared.data(for: URLRequest(url: feed, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20))
        if let http = response as? HTTPURLResponse, http.statusCode != 200 { throw Failure("GitHub answered with error \(http.statusCode).") }
        let update = try Update(release: data)
        return isNewer(update.version, than: appVersion) ? update : nil
    }

    /// Downloads the new version, checks it, and puts it where this copy is. This copy stays as it is if anything fails.
    func install() async throws {
        func run(_ tool: String, _ arguments: String...) throws {
            let p = Process()
            (p.executableURL, p.arguments, p.standardError) = (URL(fileURLWithPath: tool), arguments, FileHandle.nullDevice)
            try p.run()
            p.waitUntilExit()
            if p.terminationStatus != 0 { throw Failure("The download is damaged.") }
        }
        let (zip, _) = try await URLSession.shared.download(from: file)
        defer { try? FileManager.default.removeItem(at: zip) }
        let sum = SHA256.hash(data: try Data(contentsOf: zip)).map { String(format: "%02x", $0) }.joined()
        guard sum == sha256.lowercased() else { throw Failure("The download is damaged.") }

        let here = Bundle.main.bundleURL
        let temp = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: here, create: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        try run("/usr/bin/ditto", "-x", "-k", zip.path, temp.path)
        let new = temp.appendingPathComponent("StorageTree.app")
        try run("/usr/bin/codesign", "--verify", "--strict", new.path)
        let info = NSDictionary(contentsOf: new.appendingPathComponent("Contents/Info.plist"))
        guard info?["CFBundleIdentifier"] as? String == Bundle.main.bundleIdentifier, info?["CFBundleShortVersionString"] as? String == version else {
            throw Failure("The download is not StorageTree \(version).")
        }
        _ = try FileManager.default.replaceItemAt(here, withItemAt: new)
    }

    /// Opens the new copy once this one has ended.
    static func restart() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "while kill -0 \"$0\" 2>/dev/null; do sleep 0.2; done; open \"$1\"", "\(getpid())", Bundle.main.bundleURL.path]
        try? p.run()
        NSApp.terminate(nil)
    }
}

// MARK: - Views

func adaptive(_ light: Int, _ dark: Int) -> NSColor {
    func color(_ v: Int) -> NSColor {
        NSColor(srgbRed: CGFloat(v >> 16) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
    }
    return NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? color(dark) : color(light) }
}
let palette = [adaptive(0x257de0, 0x338ced), adaptive(0xf47230, 0xe76624), adaptive(0x00b894, 0x00a888), adaptive(0xf2a600, 0xd28e05),
               adaptive(0xee7fac, 0xe24d8b), adaptive(0x008a17, 0x0aac23), adaptive(0x6a4ce2, 0x9887ef)]
let restColor = adaptive(0xa9adb5, 0x6b6f78), freeColor = adaptive(0xe3e5ea, 0x34373d)

func style(_ size: CGFloat, _ color: NSColor, bold: Bool = false, align: NSTextAlignment = .left,
           cut: NSLineBreakMode = .byTruncatingMiddle) -> [NSAttributedString.Key: Any] {
    let p = NSMutableParagraphStyle()
    p.alignment = align
    p.lineBreakMode = cut
    return [.font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: bold ? .semibold : .regular), .foregroundColor: color, .paragraphStyle: p]
}

struct Slice {
    let name: String, size: Int64, color: NSColor, opens: Bool, labelColor: NSColor
}

/// The chart, as a circle or as bars. It redraws only when the pointer moves onto a different slice.
final class ChartView: NSView {
    var slices: [Slice] = [], total: Int64 = 0, title = "", canGoBack = false, bars = false
    var hover: Int? { didSet { if hover != oldValue { needsDisplay = true } } }
    var onHover: (Int?) -> Void = { _ in }, onOpen: (Int) -> Void = { _ in }, onBack: () -> Void = {}
    override var isFlipped: Bool { true }

    private var radius: CGFloat { min(bounds.width, bounds.height) / 2 - 4 }
    private var hole: CGFloat { radius * 0.575 }

    // Bars: a heading, then one row per slice with its name above its bar.
    private let heading: CGFloat = 64
    private var rowHeight: CGFloat { min(46, (bounds.height - heading) / CGFloat(max(slices.count, 1))) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow], owner: self))
    }

    private func hit(_ event: NSEvent) -> (slice: Int?, inHole: Bool) { hit(convert(event.locationInWindow, from: nil)) }
    func hit(_ p: NSPoint) -> (slice: Int?, inHole: Bool) {
        if bars {
            let row = Int(((p.y - heading) / rowHeight).rounded(.down))
            return (bounds.contains(p) && slices.indices.contains(row) ? row : nil, false)
        }
        let x = p.x - bounds.midX, y = p.y - bounds.midY, d = hypot(x, y)
        guard d > hole && d < radius && total > 0 else { return (nil, d <= hole) }
        var angle = atan2(x, -y) / (2 * .pi)
        if angle < 0 { angle += 1 }
        var left = Int64(angle * Double(total))
        for (i, s) in slices.enumerated() where s.size > 0 {
            left -= s.size
            if left < 0 { return (i, false) }
        }
        return (nil, false)
    }
    override func mouseMoved(with event: NSEvent) {
        let at = hit(event)
        let clickable = at.slice.map { slices[$0].opens } ?? (at.inHole && canGoBack)
        (clickable ? NSCursor.pointingHand : .arrow).set()
        if at.slice != hover { onHover(at.slice) }
    }
    override func mouseExited(with event: NSEvent) { NSCursor.arrow.set(); onHover(nil) }
    override func mouseUp(with event: NSEvent) {
        let at = hit(event)
        if let i = at.slice { if slices[i].opens { onOpen(i) } } else if at.inHole && canGoBack { onBack() }
    }

    override func draw(_ dirty: NSRect) { if bars { drawBars() } else { drawCircle() } }

    private func drawBars() {
        let w = bounds.width, valueWidth: CGFloat = 80, thick = min(16, rowHeight - 20)
        (sizeText(total) as NSString).draw(in: NSRect(x: 0, y: 0, width: w, height: 36), withAttributes: style(28, .labelColor, bold: true))
        (title as NSString).draw(in: NSRect(x: 0, y: 36, width: w, height: 18), withAttributes: style(13, .secondaryLabelColor))
        let largest = Double(max(slices.map(\.size).max() ?? 0, 1))
        for (i, s) in slices.enumerated() {
            let y = heading + CGFloat(i) * rowHeight, length = max(2, (w - valueWidth) * Double(s.size) / largest)
            (s.name as NSString).draw(in: NSRect(x: 0, y: y, width: w - 60, height: 17), withAttributes: style(13, .labelColor))
            if hover == i {
                (percentText(s.size, total) as NSString).draw(in: NSRect(x: w - 60, y: y, width: 60, height: 17),
                                                              withAttributes: style(13, .secondaryLabelColor, align: .right))
            }
            s.color.withAlphaComponent(hover == nil || hover == i ? 1 : 0.35).setFill()
            // Rounded at the end, square at the baseline.
            let bar = NSRect(x: 0, y: y + 18, width: length, height: thick), r = min(4, length / 2, thick / 2)
            let shape = NSBezierPath()
            shape.move(to: bar.origin)
            shape.appendArc(from: NSPoint(x: bar.maxX, y: bar.minY), to: NSPoint(x: bar.maxX, y: bar.maxY), radius: r)
            shape.appendArc(from: NSPoint(x: bar.maxX, y: bar.maxY), to: NSPoint(x: bar.minX, y: bar.maxY), radius: r)
            shape.line(to: NSPoint(x: bar.minX, y: bar.maxY))
            shape.close()
            shape.fill()
            (sizeText(s.size) as NSString).draw(in: NSRect(x: length + 8, y: bar.midY - 8, width: valueWidth - 8, height: 16),
                                                withAttributes: style(12, .secondaryLabelColor))
        }
    }

    private func drawCircle() {
        let c = NSPoint(x: bounds.midX, y: bounds.midY), mid = (radius + hole) / 2
        if total == 0 {
            let ring = NSBezierPath(ovalIn: NSRect(x: c.x - mid, y: c.y - mid, width: mid * 2, height: mid * 2))
            ring.lineWidth = radius - hole
            freeColor.setStroke()
            ring.stroke()
        }
        var start = -90.0
        for (i, s) in slices.enumerated() where s.size > 0 {
            let sweep = Double(s.size) / Double(total) * 360, end = start + sweep
            let path = NSBezierPath()
            path.appendArc(withCenter: c, radius: radius, startAngle: start, endAngle: end)
            path.appendArc(withCenter: c, radius: hole, startAngle: end, endAngle: start, clockwise: true)
            path.close()
            s.color.withAlphaComponent(hover == nil || hover == i ? 1 : 0.35).setFill()
            path.fill()
            if sweep < 359.9 {
                NSColor.windowBackgroundColor.setStroke()
                path.lineWidth = 2
                path.stroke()
            }
            if sweep > 17 {
                let a = (start + sweep / 2) * .pi / 180
                ("\(Int((Double(s.size) / Double(total) * 100).rounded()))%" as NSString).draw(
                    in: NSRect(x: c.x + mid * cos(a) - 30, y: c.y + mid * sin(a) - 8, width: 60, height: 16),
                    withAttributes: style(13, s.labelColor, bold: true, align: .center))
            }
            start = end
        }
        let s = hover.map { slices[$0] }, w = hole * 1.6
        func line(_ text: String, _ y: CGFloat, _ h: CGFloat, _ attributes: [NSAttributedString.Key: Any]) {
            (text as NSString).draw(in: NSRect(x: c.x - w / 2, y: c.y + y, width: w, height: h), withAttributes: attributes)
        }
        line(sizeText(s?.size ?? total), -34, 40, style(30, .labelColor, bold: true, align: .center))
        line(s?.name ?? title, 8, 20, style(13, .secondaryLabelColor, align: .center))
        if let s { line(percentText(s.size, total), 30, 20, style(13, .secondaryLabelColor, align: .center)) }
        else if canGoBack { line("Go back", 30, 20, style(13, .controlAccentColor, align: .center)) }
    }
}

/// One row, drawn directly instead of built from five subviews.
final class RowView: NSView {
    static let name = style(14, .labelColor), link = style(14, .controlAccentColor), path = style(12, .secondaryLabelColor)
    static let size = style(14, .labelColor, align: .right), percent = style(12, .secondaryLabelColor, align: .right)
    var item: Item?, pathText = "", percentText = "", color = restColor
    var lit = false { didSet { if lit != oldValue { needsDisplay = true } } }
    override var isFlipped: Bool { true }

    override func draw(_ dirty: NSRect) {
        guard let item else { return }
        if lit {
            NSColor.labelColor.withAlphaComponent(0.07).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
        }
        color.setFill()
        NSBezierPath(roundedRect: NSRect(x: 10, y: 10, width: 12, height: 12), xRadius: 3, yRadius: 3).fill()
        let right: CGFloat = 90, w = bounds.width - 32 - right - 20
        (item.name as NSString).draw(in: NSRect(x: 32, y: 6, width: w, height: 19), withAttributes: item.opens ? Self.link : Self.name)
        (pathText as NSString).draw(in: NSRect(x: 32, y: 26, width: w, height: 16), withAttributes: Self.path)
        let x = bounds.width - right - 10
        (sizeText(item.size) as NSString).draw(in: NSRect(x: x, y: 6, width: right, height: 19), withAttributes: Self.size)
        (percentText as NSString).draw(in: NSRect(x: x, y: 26, width: right, height: 16), withAttributes: Self.percent)
    }
}

final class ListView: NSTableView {
    var onHover: (Int?) -> Void = { _ in }, onReturn: () -> Void = {}
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.filter { $0.owner === self && $0.options.contains(.mouseMoved) }.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    override func mouseMoved(with event: NSEvent) {
        let r = row(at: convert(event.locationInWindow, from: nil))
        onHover(r < 0 ? nil : r)
    }
    override func mouseExited(with event: NSEvent) { onHover(nil) }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76 { onReturn() } else { super.keyDown(with: event) }
    }
}

/// Lays out with plain frames; there is no constraint solver to run.
final class RootView: NSView {
    var arrange: (NSSize) -> Void = { _ in }
    override var isFlipped: Bool { true }
    override func setFrameSize(_ size: NSSize) { super.setFrameSize(size); arrange(size) }
}

// MARK: - App

func hasFullDiskAccess() -> Bool {
    // Only readable with Full Disk Access, and trying it never shows a prompt.
    let fd = open("/Library/Application Support/com.apple.TCC/TCC.db", O_RDONLY)
    if fd >= 0 { close(fd) }
    return fd >= 0
}

final class App: NSObject, NSApplicationDelegate, NSTableViewDataSource, NSTableViewDelegate, NSMenuItemValidation {
    struct Place {
        enum Node { case overview, folder(Int), category(Int) }
        let node: Node, name: String, skip: Int
    }
    var window: NSWindow!
    let root = RootView(), chart = ChartView(), list = ListView(), scroll = NSScrollView(), crumbs = NSPathControl()
    let status = NSTextField(labelWithString: ""), detail = NSTextField(wrappingLabelWithString: ""), bar = NSProgressIndicator()
    lazy var mode = NSSegmentedControl(labels: ["Circle", "Bars"], trackingMode: .selectOne, target: self, action: #selector(pickMode))
    lazy var back = NSButton(title: "Back", target: self, action: #selector(goBack))
    lazy var rescan = NSButton(title: "Scan Again", target: self, action: #selector(startScan))
    lazy var deniedButton = NSButton(title: "", target: self, action: #selector(showDenied))
    lazy var help = NSButton(title: "How Sizes Are Measured", target: self, action: #selector(showHelp))
    lazy var allow = NSButton(title: "Open Full Disk Access Settings", target: self, action: #selector(openSettings))
    lazy var start = NSButton(title: "Scan Without It", target: self, action: #selector(startScan))

    var tree: Tree?, groups: [[Item]] = [], trail: [Place] = []
    var items: ArraySlice<Item> = [], slices: [Slice] = [], total: Int64 = 0, colored = 0, litRow: Int?
    var scanning = false

    func applicationDidFinishLaunching(_ note: Notification) {
        buildMenu()
        for v in [chart, scroll, crumbs, status, detail, bar, mode, back, rescan, deniedButton, help, allow, start] as [NSView] { root.addSubview(v) }
        let column = NSTableColumn()
        column.resizingMask = .autoresizingMask
        list.addTableColumn(column)
        list.headerView = nil
        list.rowHeight = 48
        list.style = .plain
        list.backgroundColor = .clear
        list.dataSource = self
        list.delegate = self
        list.target = self
        list.action = #selector(clickRow)
        list.menu = NSMenu()
        list.menu!.addItem(withTitle: "Show in Finder", action: #selector(revealRow), keyEquivalent: "").target = self
        list.menu!.addItem(withTitle: "Copy Path", action: #selector(copyRow), keyEquivalent: "").target = self
        list.setAccessibilityLabel("Contents, largest first")
        list.onReturn = { [unowned self] in open(row: list.selectedRow) }
        list.onHover = { [unowned self] row in highlight(row: row, slice: row.flatMap { $0 < colored ? $0 : nil }) }
        scroll.documentView = list
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        chart.onHover = { [unowned self] i in highlight(row: i.flatMap { $0 < colored ? $0 : nil }, slice: i) }
        chart.onOpen = { [unowned self] i in i < colored ? open(row: i) : openRest() }
        chart.onBack = { [unowned self] in goBack() }
        chart.setAccessibilityElement(true)
        chart.setAccessibilityRole(.image)
        mode.setAccessibilityLabel("Chart type")
        setBars(UserDefaults.standard.bool(forKey: "bars"))
        crumbs.isEditable = false
        crumbs.refusesFirstResponder = true
        crumbs.target = self
        crumbs.action = #selector(clickCrumb)
        bar.isIndeterminate = false
        bar.maxValue = 1
        status.alignment = .center
        status.font = .systemFont(ofSize: 15)
        detail.alignment = .center
        detail.textColor = .secondaryLabelColor
        root.arrange = { [unowned self] in arrange($0) }

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1040, height: 640),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "StorageTree"
        window.contentMinSize = NSSize(width: 720, height: 460)
        window.isReleasedWhenClosed = false
        window.contentView = root
        window.center()
        window.setFrameAutosaveName("main")
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        if appVersion != "0.0" { lookForUpdate(asked: false) }

        if hasFullDiskAccess() || CommandLine.arguments.contains("--scan-now") { startScan() } else {
            showMessage("StorageTree needs Full Disk Access to measure everything",
                        "Turn it on for StorageTree in System Settings, then reopen the app. Without it, macOS asks about protected folders one by one and some stay unread. The scan only reads names and sizes.")
            allow.isHidden = false
            start.isHidden = false
        }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }
    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    func buildMenu() {
        let bar = NSMenu()
        func menu(_ title: String, _ entries: [(String, Selector, String)]) {
            let m = NSMenu(title: title)
            for (name, action, key) in entries { m.addItem(withTitle: name, action: action, keyEquivalent: key) }
            bar.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = m
        }
        menu("StorageTree", [("About StorageTree", #selector(NSApplication.orderFrontStandardAboutPanel(_:)), ""),
                                ("Check for Updates…", #selector(checkForUpdates), ""),
                                ("Hide StorageTree", #selector(NSApplication.hide(_:)), "h"),
                                ("Quit StorageTree", #selector(NSApplication.terminate(_:)), "q")])
        menu("View", [("Circle", #selector(showCircle), "1"), ("Bars", #selector(showBars), "2"),
                      ("Back", #selector(goBack), "["), ("Scan Again", #selector(startScan), "r")])
        menu("Window", [("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"), ("Close", #selector(NSWindow.performClose(_:)), "w")])
        NSApp.mainMenu = bar
    }
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        item.state = item.action == (chart.bars ? #selector(showBars) : #selector(showCircle)) ? .on : .off
        return switch item.action {
        case #selector(goBack): trail.count > 1
        case #selector(startScan): !scanning
        case #selector(revealRow), #selector(copyRow): clickedPath != nil
        default: true
        }
    }

    func arrange(_ size: NSSize) {
        let w = size.width, h = size.height, pad: CGFloat = 20
        back.frame = NSRect(x: pad, y: 14, width: 70, height: 28)
        rescan.frame = NSRect(x: w - pad - 110, y: 14, width: 110, height: 28)
        crumbs.frame = NSRect(x: 100, y: 16, width: w - 100 - 300, height: 24)
        mode.frame = NSRect(x: w - pad - 110 - 150, y: 16, width: 140, height: 24)
        let side = min(480, w * 0.42), body = h - 56 - 52
        chart.frame = NSRect(x: pad, y: 56, width: side, height: chart.bars ? body : min(side, body))
        scroll.frame = NSRect(x: pad + side + 24, y: 56, width: w - side - 24 - pad * 2, height: body)
        help.frame = NSRect(x: pad, y: h - 40, width: 190, height: 28)
        deniedButton.frame = NSRect(x: pad + 200, y: h - 40, width: 260, height: 28)
        let mid = h / 2 - 60, wide = min(620, w - 40)
        status.frame = NSRect(x: (w - wide) / 2, y: mid - 32, width: wide, height: 22)
        bar.frame = NSRect(x: w / 2 - 210, y: mid, width: 420, height: 20)
        detail.frame = NSRect(x: (w - wide) / 2, y: mid + 28, width: wide, height: 54)
        allow.frame = NSRect(x: w / 2 - 205, y: mid + 96, width: 250, height: 28)
        start.frame = NSRect(x: w / 2 + 55, y: mid + 96, width: 150, height: 28)
    }

    func setBars(_ on: Bool) {
        chart.bars = on
        chart.hover = nil
        chart.needsDisplay = true
        mode.selectedSegment = on ? 1 : 0
        UserDefaults.standard.set(on, forKey: "bars")
        arrange(root.bounds.size)
    }
    @objc func pickMode() { setBars(mode.selectedSegment == 1) }
    @objc func showCircle() { setBars(false) }
    @objc func showBars() { setBars(true) }

    /// Shows the centre message and hides the results.
    func showMessage(_ title: String, _ text: String) {
        for v in [chart, scroll, crumbs, mode, back, rescan, deniedButton, help, allow, start, bar] as [NSView] { v.isHidden = true }
        status.isHidden = false
        detail.isHidden = false
        status.stringValue = title
        detail.stringValue = text
    }

    // MARK: Scanning

    @objc func startScan() {
        guard !scanning else { return }
        scanning = true
        // Drop the old results first, so two trees are never in memory at once.
        (tree, groups, trail, items, slices) = (nil, [], [], [], [])
        list.reloadData()
        showMessage("Starting the scan", "")
        bar.doubleValue = 0
        bar.isHidden = false
        // Utility priority: macOS favours the efficiency cores and lets other apps go first.
        DispatchQueue.global(qos: .utility).async { [self] in
            let tree = Tree(), used = Volumes()?.used[dataVolume] ?? 0
            do {
                try tree.scan(dataVolume) { path in
                    let (files, bytes) = (tree.files, tree.bytes)
                    DispatchQueue.main.async { [self] in
                        guard window.occlusionState.contains(.visible) else { return }
                        status.stringValue = "Scanning: \(files.formatted()) files, \(sizeText(bytes)) so far"
                        detail.stringValue = show(path)
                        if used > 0 { bar.doubleValue = Double(bytes) / Double(used) }
                    }
                }
                tree.volumes = Volumes()
                let groups = tree.categorize(home: dataVolume + NSHomeDirectory())
                malloc_zone_pressure_relief(nil, 0)  // hand scan-time memory back to macOS
                DispatchQueue.main.async { [self] in finish(tree, groups) }
            } catch {
                DispatchQueue.main.async { [self] in
                    scanning = false
                    showMessage("The scan stopped", error.localizedDescription)
                    rescan.isHidden = false
                }
            }
        }
    }

    func finish(_ tree: Tree, _ groups: [[Item]]) {
        scanning = false
        (self.tree, self.groups) = (tree, groups)
        for v in [status, detail, bar] as [NSView] { v.isHidden = true }
        for v in [chart, scroll, crumbs, mode, back, rescan, help] as [NSView] { v.isHidden = false }
        deniedButton.isHidden = tree.denied.isEmpty
        deniedButton.title = "\(tree.denied.count.formatted()) Folders Could Not Be Read"
        go([Place(node: .overview, name: "This Mac", skip: 0)])
        window.makeFirstResponder(list)
    }

    // MARK: Browsing

    func go(_ to: [Place]) {
        guard let tree, let here = to.last else { return }
        trail = to
        let all = switch here.node {
        case .overview: tree.overview(groups)
        case .folder(let i): tree.children(i)
        case .category(let c): groups[c]
        }
        items = all.dropFirst(here.skip)
        total = items.reduce(0) { $0 + $1.size }

        // Colour the biggest items; fold the rest into one slice that can be opened too.
        slices = []
        var isOverview = false, used = 0
        if case .overview = here.node { isOverview = true }
        for x in items {
            if x.kind == .free || x.kind == .gap {
                slices.append(Slice(name: x.name, size: x.size, color: x.kind == .free ? freeColor : restColor, opens: false,
                                    labelColor: x.kind == .free ? .labelColor : .white))
                continue
            }
            if used >= palette.count || x.size == 0 || (!isOverview && used > 0 && Double(x.size) < Double(total) * 0.005) { break }
            slices.append(Slice(name: x.name, size: x.size, color: palette[used], opens: x.opens, labelColor: used == 3 ? .black : .white))
            used += 1
        }
        colored = slices.count
        let rest = items.dropFirst(colored), restSize = rest.reduce(0) { $0 + $1.size }
        if rest.count == 1, let x = rest.first, restSize > 0 {
            slices.append(Slice(name: x.name, size: x.size, color: restColor, opens: x.opens, labelColor: .white))
            colored += 1
        } else if restSize > 0 {
            slices.append(Slice(name: "\(rest.count.formatted()) smaller items", size: restSize, color: restColor, opens: true, labelColor: .white))
        }

        (chart.slices, chart.total, chart.title, chart.canGoBack) = (slices, total, here.name, to.count > 1)
        chart.hover = nil
        chart.needsDisplay = true
        chart.setAccessibilityLabel("\(here.name), \(sizeText(total)). The list next to this chart has the same data.")
        litRow = nil
        list.reloadData()
        list.deselectAll(nil)
        if !items.isEmpty { list.scrollRowToVisible(0) }
        back.isEnabled = to.count > 1
        crumbs.pathItems = to.map { let item = NSPathControlItem(); item.title = $0.name; return item }
    }

    func open(row: Int) {
        guard items.indices.contains(items.startIndex + row), row >= 0 else { return }
        let x = items[items.startIndex + row]
        switch x.kind {
        case .folder(let i): go(trail + [Place(node: .folder(i), name: x.name, skip: 0)])
        case .category(let c): go(trail + [Place(node: .category(c), name: x.name, skip: 0)])
        default: break
        }
    }
    func openRest() {
        guard let here = trail.last else { return }
        go(trail + [Place(node: here.node, name: "Smaller items", skip: here.skip + colored)])
    }
    @objc func goBack() { if trail.count > 1 { go(trail.dropLast()) } }
    @objc func clickRow() { open(row: list.clickedRow) }
    @objc func clickCrumb() {
        guard let hit = crumbs.clickedPathItem, let i = crumbs.pathItems.firstIndex(where: { $0 === hit }), i < trail.count - 1 else { return }
        go(Array(trail[...i]))
    }

    func highlight(row: Int?, slice: Int?) {
        chart.hover = slice
        guard row != litRow else { return }
        for (r, on) in [(litRow, false), (row, true)] {
            if let r, r < list.numberOfRows { (list.view(atColumn: 0, row: r, makeIfNecessary: false) as? RowView)?.lit = on }
        }
        litRow = row
    }

    var clickedPath: String? {
        let i = items.startIndex + list.clickedRow
        guard let tree, list.clickedRow >= 0, items.indices.contains(i) else { return nil }
        return items[i].realPath(tree).map(show)
    }
    @objc func revealRow() {
        if let p = clickedPath { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)]) }
    }
    @objc func copyRow() {
        guard let p = clickedPath else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(p, forType: .string)
    }

    func numberOfRows(in table: NSTableView) -> Int { items.count }
    func tableView(_ table: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("row")
        let v = table.makeView(withIdentifier: id, owner: nil) as? RowView ?? RowView()
        guard let tree else { return v }
        let x = items[items.startIndex + row]
        v.identifier = id
        (v.item, v.pathText, v.percentText) = (x, x.path(tree), percentText(x.size, total))
        v.color = row < colored ? slices[row].color : restColor
        v.lit = row == litRow
        v.needsDisplay = true
        v.setAccessibilityElement(true)
        v.setAccessibilityRole(x.opens ? .button : .staticText)
        v.setAccessibilityLabel("\(x.name), \(sizeText(x.size)), \(v.percentText)")
        return v
    }

    // MARK: Updating

    @objc func checkForUpdates() { lookForUpdate(asked: true) }

    /// Runs each time the app opens. Unless you asked, it says nothing when there is no news or no connection.
    func lookForUpdate(asked: Bool) {
        Task { @MainActor in
            do {
                if let update = try await Update.find() { offer(update) }
                else if asked { tell("StorageTree is up to date", "You have version \(appVersion).") }
            } catch { if asked { tell("Could not check for updates", error.localizedDescription) } }
        }
    }

    func offer(_ update: Update) {
        guard window.isVisible, window.attachedSheet == nil else { return }
        let a = NSAlert()
        a.messageText = "StorageTree \(update.version) is available"
        a.informativeText = "You have version \(appVersion). StorageTree will download the new version and reopen."
        a.addButton(withTitle: "Install and Restart")
        a.addButton(withTitle: "Skip for Now").keyEquivalent = "\u{1b}"
        a.beginSheetModal(for: window) { [self] in
            guard $0 == .alertFirstButtonReturn else { return }
            window.subtitle = "Downloading update…"
            Task { @MainActor in
                do {
                    try await update.install()
                    Update.restart()
                } catch {
                    window.subtitle = ""
                    let b = NSAlert()
                    b.messageText = "StorageTree could not be updated"
                    b.informativeText = "\(error.localizedDescription) Your current version still works. You can also download the new one yourself."
                    b.addButton(withTitle: "Open Download Page")
                    b.addButton(withTitle: "Cancel")
                    guard window.attachedSheet == nil else { return }
                    b.beginSheetModal(for: window) { if $0 == .alertFirstButtonReturn { NSWorkspace.shared.open(downloadPage) } }
                }
            }
        }
    }

    func tell(_ title: String, _ text: String) {
        guard window.isVisible, window.attachedSheet == nil else { return }
        let a = NSAlert()
        (a.messageText, a.informativeText) = (title, text)
        a.beginSheetModal(for: window)
    }

    // MARK: Notes

    @objc func openSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
    }
    @objc func showHelp() {
        let a = NSAlert()
        a.messageText = "How sizes are measured"
        a.informativeText = "Sizes are space used on disk, in the same decimal units Finder uses. iCloud files that are not downloaded count as zero. Copies made with Duplicate in Finder share space until one changes, but each copy shows its full size here, so folders with many copies can look larger than the space you would get back."
        a.beginSheetModal(for: window)
    }
    @objc func showDenied() {
        guard let tree else { return }
        let a = NSAlert()
        a.messageText = "\(tree.denied.count.formatted()) folders could not be read"
        a.informativeText = "macOS protects these folders. To include more of them, turn on Full Disk Access for StorageTree, then reopen it. A few system folders stay locked either way."
        let area = NSTextView.scrollableTextView()
        area.frame = NSRect(x: 0, y: 0, width: 420, height: 180)
        let text = area.documentView as! NSTextView
        text.isEditable = false
        text.string = tree.denied.prefix(200).map { show(tree.path(Int($0))) }.joined(separator: "\n")
        a.accessoryView = area
        a.addButton(withTitle: "Done")
        a.addButton(withTitle: "Open Settings")
        a.beginSheetModal(for: window) { [self] in if $0 == .alertSecondButtonReturn { openSettings() } }
    }
}

// MARK: - Self-check

func check(_ ok: Bool, _ what: String) { if !ok { print("FAILED: " + what); exit(1) } }

func test() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.resolvingSymlinksInPath().path + "/storagetree-" + UUID().uuidString
    defer { try? fm.removeItem(atPath: root) }
    func put(_ path: String, _ kb: Int) throws {
        let url = URL(fileURLWithPath: root + "/" + path)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((0..<kb * 1024).map { _ in UInt8.random(in: 0...255) }).write(to: url)
    }
    for (path, kb) in [("Applications/A.app/bin", 64), ("Library/Developer/sdk", 32), ("Library/Fonts/f", 16), ("Users/me/Documents/a/b/deep", 128),
                       ("Users/me/Pictures/p", 8), ("Users/me/.cargo/c", 8), ("Users/me/Library/Caches/x", 24), ("Users/you/z", 4),
                       ("Users/me/Documents/ünï/e", 0)] { try put(path, kb) }
    let docs = root + "/Users/me/Documents"
    try fm.linkItem(atPath: docs + "/a/b/deep", toPath: docs + "/hard")
    try fm.linkItem(atPath: docs + "/a/b/deep", toPath: docs + "/hard2")
    try fm.createSymbolicLink(atPath: root + "/Users/me/loop", withDestinationPath: "/")
    let t = Tree()
    try t.scan(root)
    let groups = t.categorize(home: root + "/Users/me")
    let kb = groups.map { $0.reduce(0) { $0 + $1.size } / 1024 }
    check(kb == [64, 128, 8, 40, 24, 16, 4], "category sizes \(kb)")
    check(t.overview(groups).reduce(0) { $0 + $1.size } == t.folders[0].size, "categories must cover every byte once")
    let d = t.find(docs)
    check(d != nil && t.path(d!) == docs, "path round trip")
    check(t.children(d).reduce(0) { $0 + $1.size } == 128 * 1024, "hard link counted twice")
    check(t.find(docs + "/ünï") != nil, "non-ASCII folder name")
    try fm.removeItem(atPath: docs + "/ünï")
    check(!t.children(d).contains { $0.name == "ünï" }, "deleted folder still listed")
    check(show(dataVolume + "/Users/me") == "/Users/me" && show(dataVolume + "/System/x") == dataVolume + "/System/x", "display path")
    check(sizeText(999_600) == "1.0 MB" && sizeText(512) == "512 bytes", "size text")
    check(isNewer("1.10", than: "1.9") && isNewer("2.0", than: "1.9.9") && isNewer("1.0.1", than: "1.0"), "newer version")
    check(!isNewer("1.0", than: "1.0.0") && !isNewer("1.0", than: "1.1") && !isNewer("", than: "0.0"), "not a newer version")
    let release = #"{"tag_name":"v1.2","assets":[{"name":"x","browser_download_url":"https://e.com/x"},{"name":"StorageTree-mac.zip","browser_download_url":"https://e.com/z","digest":"sha256:ab"}]}"#
    let update = try? Update(release: Data(release.utf8))
    check(update?.version == "1.2" && update?.file.absoluteString == "https://e.com/z" && update?.sha256 == "ab", "release details")
    check((try? Update(release: Data(release.replacingOccurrences(of: "sha256:ab", with: "").utf8))) == nil, "a download without a checksum was accepted")
    let chart = ChartView(frame: NSRect(x: 0, y: 0, width: 400, height: 400))
    chart.slices = [3, 1].map { Slice(name: "", size: $0, color: restColor, opens: false, labelColor: .white) }
    chart.total = 4
    check(chart.hit(NSPoint(x: 350, y: 200)).slice == 0 && chart.hit(NSPoint(x: 90, y: 90)).slice == 1, "circle hit test")
    check(chart.hit(NSPoint(x: 200, y: 200)).inHole, "circle hole hit test")
    chart.bars = true
    check(chart.hit(NSPoint(x: 5, y: 70)).slice == 0 && chart.hit(NSPoint(x: 5, y: 115)).slice == 1, "bar hit test")
    check(chart.hit(NSPoint(x: 5, y: 10)).slice == nil && chart.hit(NSPoint(x: 5, y: 300)).slice == nil, "bar hit outside rows")
    print("ok")
}

// Stop the scan from pulling iCloud-only folders down to disk.
guard setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_PROCESS, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0 else {
    print("Could not turn off iCloud downloads, so the scan was not started.")
    exit(1)
}
if CommandLine.arguments.contains("--test") {
    try test()
} else if let i = CommandLine.arguments.firstIndex(of: "--update") {
    // Another feed can be named after it, for testing.
    let feed = i + 1 < CommandLine.arguments.count ? URL(string: CommandLine.arguments[i + 1])! : updateFeed
    Task.detached {
        do {
            guard let update = try await Update.find(feed) else { print("Up to date (\(appVersion))"); exit(0) }
            try await update.install()
            print("Updated from \(appVersion) to \(update.version)")
            exit(0)
        } catch { print("Not updated: \(error.localizedDescription)"); exit(1) }
    }
    dispatchMain()
} else if CommandLine.arguments.contains("--scan") {
    let t = Tree()
    try t.scan(dataVolume)
    t.volumes = Volumes()
    for x in t.overview(t.categorize(home: dataVolume + NSHomeDirectory())) { print(x.size, x.name, separator: "\t") }
    print("\(t.files) files, \(t.folders.count) folders, \(t.denied.count) unreadable, \(t.bytes) bytes")
} else {
    let app = NSApplication.shared, delegate = App()
    app.delegate = delegate
    app.run()
}
