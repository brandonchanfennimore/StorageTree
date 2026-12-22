#!/usr/bin/env python3
"""StorageTree: scan this Mac and browse disk usage as a circle or as bars.

Run:        python3 storagetree.py          (opens http://127.0.0.1:8765)
Self-check: python3 storagetree.py --test

Read-only. Nothing is deleted, moved, or sent anywhere.
"""
import ctypes
import json
import os
import subprocess
import sys
import threading
import webbrowser
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

PORT = 8765
DATA = "/System/Volumes/Data"  # the writable volume; everything of yours lives here
HERE = os.path.dirname(os.path.abspath(__file__))
# Folders on DATA that macOS also shows at the normal location (firmlinks).
FIRMLINKS = ("/Applications", "/Library", "/Users", "/private", "/opt", "/cores", "/Volumes", "/usr/local")


class Scan:
    def __init__(self, root):
        self.root = root
        self.sizes = {}      # folder path -> bytes on disk, including everything inside
        self.dups = set()    # extra hard links; their bytes are already counted once
        self.denied = []     # folders macOS would not let us read
        self.files = self.bytes = 0
        self.current = root
        self.volumes = {}
        self.done = False
        self.error = None

    def run(self):
        try:
            self.walk()
            if self.root == DATA:
                self.volumes = read_volumes()
        except Exception as e:
            self.error = f"{type(e).__name__}: {e}"
        self.done = True

    def walk(self):
        dev = os.lstat(self.root).st_dev
        paths, parents, own = [self.root], [-1], [0]
        stack, links = [0], set()
        while stack:
            i = stack.pop()
            self.current = paths[i]
            try:
                with os.scandir(paths[i]) as entries:
                    for e in entries:
                        try:
                            st = e.stat(follow_symlinks=False)
                        except OSError:
                            continue  # vanished mid-scan
                        if e.is_dir(follow_symlinks=False):
                            if st.st_dev == dev:  # stay off external and network disks
                                stack.append(len(paths))
                                paths.append(e.path)
                                parents.append(i)
                                own.append(st.st_blocks * 512)
                            continue
                        self.files += 1
                        if st.st_nlink > 1:
                            if st.st_ino in links:
                                self.dups.add(e.path)
                                continue
                            links.add(st.st_ino)
                        own[i] += st.st_blocks * 512
                        self.bytes += st.st_blocks * 512
            except PermissionError:
                self.denied.append(paths[i])
            except OSError:
                pass  # vanished, or a cloud-only folder that is not on this disk
        # Parents always precede children, so one reverse pass rolls sizes up.
        for i in range(len(paths) - 1, 0, -1):
            own[parents[i]] += own[i]
        self.sizes = dict(zip(paths, own))

    def item(self, path):
        return {"id": path, "name": os.path.basename(path), "path": show(path),
                "size": self.sizes[path], "dir": True}

    def children(self, path):
        """Everything directly inside a scanned folder, largest first."""
        out = []
        try:
            with os.scandir(path) as entries:
                for e in entries:
                    if e.path in self.sizes:
                        out.append(self.item(e.path))
                    elif not e.is_dir(follow_symlinks=False):
                        try:
                            size = 0 if e.path in self.dups else e.stat(follow_symlinks=False).st_blocks * 512
                        except OSError:
                            continue
                        out.append({"id": e.path, "name": e.name, "path": show(e.path), "size": size, "dir": False})
        except OSError:
            pass
        return sorted(out, key=lambda x: -x["size"])

    def categories(self, home):
        """Split the disk so that every scanned byte lands in exactly one category."""
        cats = {k: [] for k in ("Applications", "Files and folders", "Photos, video and music",
                                "Developer tools", "App data", "macOS and system", "Other users")}
        lib = home + "/Library"
        for top in self.children(self.root):
            p = top["id"]
            if p == self.root + "/Applications":
                cats["Applications"] += self.children(p)
            elif p == self.root + "/Library":
                for c in self.children(p):
                    cats["Developer tools" if c["name"] == "Developer" else "macOS and system"].append(c)
            elif p in (self.root + "/opt", self.root + "/usr"):
                cats["Developer tools"].append(top)
            elif p != self.root + "/Users":
                cats["macOS and system"].append(top)
        for user in self.children(self.root + "/Users"):
            if user["id"] != home:
                cats["Other users"].append(user)
        for c in self.children(home):
            n = c["name"]
            if c["id"] == lib:
                for x in self.children(lib):
                    cats["Developer tools" if x["name"] == "Developer" else "App data"].append(x)
            elif n == "Applications" and c["dir"]:
                cats["Applications"] += self.children(c["id"])
            elif n in ("Pictures", "Movies", "Music"):
                cats["Photos, video and music"].append(c)
            elif n == "go" or (n.startswith(".") and n != ".Trash"):
                cats["Developer tools"].append(c)
            else:
                cats["Files and folders"].append(c)

        v = self.volumes
        if v:
            cats["macOS and system"] += [
                {"id": "vol:" + m, "name": VOLUME_NAMES.get(m, os.path.basename(m)), "path": m, "size": s, "dir": False}
                for m, s in v["mounts"].items() if m != DATA]
            hidden = v["total"] - v["free"] - sum(v["mounts"].values())
            if hidden > 0:
                cats["macOS and system"].append({"id": "vol:hidden", "name": "Recovery and disk overhead",
                                                 "path": "Not mounted, so it has no path", "size": hidden, "dir": False})
        where = {"Applications": "/Applications, ~/Applications", "Files and folders": "~ (Desktop, Documents, Downloads and more)",
                 "Photos, video and music": "~/Pictures, ~/Movies, ~/Music",
                 "Developer tools": "~/.*, ~/go, ~/Library/Developer, /Library/Developer, /opt, /usr/local",
                 "App data": "~/Library", "macOS and system": "/, /System, /Library, /private", "Other users": "/Users"}
        self.cats = {k: sorted(c, key=lambda x: -x["size"]) for k, c in cats.items()}
        out = [{"id": "cat:" + k, "name": k, "path": where[k], "size": sum(x["size"] for x in c), "dir": True}
               for k, c in self.cats.items() if c]
        if v:
            missing = v["mounts"].get(DATA, 0) - self.sizes[self.root]
            if missing > 0:
                out.append({"id": "gap", "name": "Could not be read", "path": "Protected folders and snapshots",
                            "size": missing, "dir": False})
            out.append({"id": "free", "name": "Free space", "path": "Available on this disk", "size": v["free"], "dir": False})
        return sorted(out, key=lambda x: -x["size"])

    def node(self, id, home):
        if id == "":
            return self.categories(home)
        if id.startswith("cat:"):
            if not hasattr(self, "cats"):
                self.categories(home)
            return self.cats.get(id[4:])
        # Only folders seen by the scan are served, so no arbitrary path gets through.
        return self.children(id) if id in self.sizes else None


VOLUME_NAMES = {"/": "macOS", "/System/Volumes/VM": "Swap and sleep memory",
                "/System/Volumes/Preboot": "Startup files", "/System/Volumes/Update": "macOS updates"}


def read_volumes():
    """Volumes that share the startup disk's APFS container, from df."""
    rows = [l.split(None, 5) for l in subprocess.check_output(["df", "-kP"], text=True).splitlines()[1:]]
    disk = next(r[0] for r in rows if r[5] == DATA).rsplit("s", 1)[0] + "s"
    # One volume can be mounted twice (disk3s1 and its snapshot disk3s1s1); keep the shortest mount path.
    unique = {}
    for r in sorted((r for r in rows if r[0].startswith(disk)), key=lambda r: len(r[5])):
        unique.setdefault(r[0][len(disk):].split("s")[0], r)
    rows = list(unique.values())
    return {"total": int(rows[0][1]) * 1024, "free": int(rows[0][3]) * 1024,
            "mounts": {r[5]: int(r[2]) * 1024 for r in rows}}


def show(path):
    """The path as Finder and Terminal show it."""
    short = path[len(DATA):] if path.startswith(DATA + "/") else ""
    return short if any(short == f or short.startswith(f + "/") for f in FIRMLINKS) else path


def no_cloud_downloads():
    """Stop the scan from pulling iCloud-only folders down to disk."""
    # setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_PROCESS, ..._OFF)
    if ctypes.CDLL(None, use_errno=True).setiopolicy_np(3, 0, 1) != 0:
        sys.exit("Could not turn off iCloud downloads, so the scan was not started.")


scan = None
scan_lock = threading.Lock()


def start_scan():
    global scan
    with scan_lock:
        if scan is None or scan.done:
            scan = Scan(DATA)
            threading.Thread(target=scan.run, daemon=True).start()


class Handler(BaseHTTPRequestHandler):
    def local(self):
        # Reject other hostnames so a website cannot reach this through DNS rebinding.
        if self.headers.get("Host") in (f"127.0.0.1:{PORT}", f"localhost:{PORT}"):
            return True
        self.send_error(403)

    def reply(self, body, kind="application/json", code=200):
        if kind == "application/json":
            body = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", kind + "; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if not self.local():
            return
        url, s = urlparse(self.path), scan
        if url.path == "/":
            with open(os.path.join(HERE, "index.html"), "rb") as f:
                self.reply(f.read(), "text/html")
        elif url.path == "/api/status":
            self.reply({"done": s.done, "error": s.error, "files": s.files, "bytes": s.bytes,
                        "current": show(s.current),
                        "used": s.volumes.get("mounts", {}).get(DATA), "total": s.volumes.get("total"),
                        "denied": len(s.denied), "deniedPaths": [show(p) for p in s.denied[:200]]})
        elif url.path == "/api/node" and s.done and not s.error:
            items = s.node(parse_qs(url.query).get("id", [""])[0], DATA + os.path.expanduser("~"))
            self.reply(items if items is not None else {"error": "not found"}, code=200 if items is not None else 404)
        else:
            self.send_error(404)

    def do_POST(self):
        if self.local() and self.path == "/api/rescan":
            start_scan()
            self.reply({})

    def log_message(self, *args):
        pass


def test():
    import tempfile
    with tempfile.TemporaryDirectory() as root:
        def put(path, kb):
            full = os.path.join(root, path)
            os.makedirs(os.path.dirname(full), exist_ok=True)
            with open(full, "wb") as f:
                f.write(os.urandom(kb * 1024))
        put("Applications/A.app/bin", 64)
        put("Library/Developer/sdk", 32)
        put("Library/Fonts/f", 16)
        put("Users/me/Documents/a/b/deep", 128)
        put("Users/me/Pictures/p", 8)
        put("Users/me/.cargo/c", 8)
        put("Users/me/Library/Caches/x", 24)
        put("Users/you/z", 4)
        os.link(root + "/Users/me/Documents/a/b/deep", root + "/Users/me/Documents/hard")
        os.symlink("/", root + "/Users/me/loop")
        s, home = Scan(root), root + "/Users/me"
        s.run()
        assert s.error is None, s.error
        kb = {c["name"]: c["size"] // 1024 for c in s.node("", home)}
        assert kb == {"Applications": 64, "Files and folders": 128, "Photos, video and music": 8,
                      "Developer tools": 40, "App data": 24, "macOS and system": 16, "Other users": 4}, kb
        assert sum(kb.values()) * 1024 == s.sizes[root], "categories must cover every byte once"
        assert sum(c["size"] for c in s.children(home + "/Documents")) == 128 * 1024, "hard link counted twice"
        assert s.node("/etc", home) is None, "unscanned path was served"
    assert show(DATA + "/Users/me") == "/Users/me" and show(DATA + "/System/x") == DATA + "/System/x"
    print("ok")


if __name__ == "__main__":
    if "--test" in sys.argv:
        test()
        sys.exit()
    no_cloud_downloads()
    server = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    start_scan()
    print(f"StorageTree: http://127.0.0.1:{PORT}   (Control-C to stop)")
    if "--no-open" not in sys.argv:
        webbrowser.open(f"http://127.0.0.1:{PORT}")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
