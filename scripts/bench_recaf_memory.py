#!/usr/bin/env python3
"""
Memory of a headless Recaf under a fixed workload, one JVM flag set at a time.

    python scripts/bench_recaf_memory.py --input app.jar
    python scripts/bench_recaf_memory.py --input app.jar --config mine="-XX:+UseSerialGC"

Every config starts its own Recaf (never two at once), opens the jar, runs the
same plugin calls, idles, forces one GC and is stopped again. Per phase it prints
the committed (private) memory and the working set of the Java process, and the
Java heap (committed/used, from jstat) when the JDK ships jstat.
"""
import argparse
import json
import os
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Dict, List, Optional, Tuple

REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO / "mcp-server" / "src"))

if sys.platform == "win32":
    from server import win32
else:
    win32 = None

# LEAN_JAVA_ARGS in mcp-server/src/server/windows.py; the plugin adds one GC 30 s after
# the last request (RECAF_MCP_IDLE_GC), which the "idle" phase (45 s) includes.
LEAN = "-XX:MinHeapFreeRatio=10 -XX:MaxHeapFreeRatio=20 -XX:+UseCompactObjectHeaders -XX:+UseStringDeduplication"
DEFAULT_CONFIGS = {
    "default": "",
    "lean": LEAN,
    "lean-c1": LEAN + " -XX:TieredStopAtLevel=1",
    "lean-serial": LEAN + " -XX:+UseSerialGC",
}
PHASES = ("started", "opened", "worked", "idle", "gc")
OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def memory_kb(pid: int) -> Tuple[int, int]:
    """(private, working set) in KiB; on Linux private is the resident anonymous memory."""
    if win32 is not None:
        import ctypes
        from ctypes import wintypes

        class Counters(ctypes.Structure):
            _fields_ = [("cb", wintypes.DWORD), ("PageFaultCount", wintypes.DWORD),
                        ("PeakWorkingSetSize", ctypes.c_size_t), ("WorkingSetSize", ctypes.c_size_t),
                        ("QuotaPeakPagedPoolUsage", ctypes.c_size_t), ("QuotaPagedPoolUsage", ctypes.c_size_t),
                        ("QuotaPeakNonPagedPoolUsage", ctypes.c_size_t),
                        ("QuotaNonPagedPoolUsage", ctypes.c_size_t),
                        ("PagefileUsage", ctypes.c_size_t), ("PeakPagefileUsage", ctypes.c_size_t),
                        ("PrivateUsage", ctypes.c_size_t)]

        kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
        kernel32.OpenProcess.restype = wintypes.HANDLE
        kernel32.OpenProcess.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.DWORD]
        kernel32.K32GetProcessMemoryInfo.argtypes = [wintypes.HANDLE, ctypes.c_void_p, wintypes.DWORD]
        kernel32.CloseHandle.argtypes = [wintypes.HANDLE]
        handle = kernel32.OpenProcess(0x1000 | 0x0010, False, pid)
        if not handle:
            raise OSError(f"cannot open pid {pid}")
        try:
            counters = Counters()
            counters.cb = ctypes.sizeof(Counters)
            if not kernel32.K32GetProcessMemoryInfo(handle, ctypes.byref(counters), counters.cb):
                raise OSError(f"cannot read memory of pid {pid}")
            return counters.PrivateUsage // 1024, counters.WorkingSetSize // 1024
        finally:
            kernel32.CloseHandle(handle)
    fields = {}
    with open(f"/proc/{pid}/status", encoding="ascii") as handle:
        for line in handle:
            key, _, rest = line.partition(":")
            if key in ("VmRSS", "RssAnon"):
                fields[key] = int(rest.split()[0])
    return fields.get("RssAnon", 0), fields.get("VmRSS", 0)


class Sampler(threading.Thread):
    def __init__(self, pid: int, interval: float = 0.2):
        super().__init__(daemon=True)
        self.pid = pid
        self.interval = interval
        self.peak = (0, 0)
        self.done = threading.Event()

    def run(self) -> None:
        while not self.done.is_set():
            try:
                private, ws = memory_kb(self.pid)
            except OSError:
                return
            self.peak = (max(self.peak[0], private), max(self.peak[1], ws))
            self.done.wait(self.interval)


def call(base: str, path: str, params: Optional[dict] = None, body: Optional[dict] = None,
         timeout: float = 600) -> dict:
    url = f"{base}/{path}"
    if params:
        url += "?" + urllib.parse.urlencode(params)
    data = json.dumps(body).encode() if body is not None else None
    request = urllib.request.Request(url, data=data, method="POST" if data is not None else "GET",
                                     headers={"Content-Type": "application/json"} if data else {})
    try:
        with OPENER.open(request, timeout=timeout) as response:
            return json.loads(response.read().decode("utf-8"))
    except urllib.error.HTTPError as e:
        return {"error": f"HTTP {e.code}: {e.read().decode('utf-8', 'replace')[:200]}"}


def find_plugin(host: str, first_port: int, launched: subprocess.Popen, wait: float) -> dict:
    """The plugin of the Recaf we started: its /instance reports our pid or a child of it."""
    deadline = time.monotonic() + wait
    ports = [p for p in range(first_port, first_port + 20) if p != 8751]
    while time.monotonic() < deadline:
        if launched.poll() is not None:
            raise RuntimeError(f"Recaf exited with code {launched.returncode}")
        listening = win32.listening_ports() if win32 is not None else None
        for port in ports:
            if listening is not None and port not in listening:
                continue
            try:
                info = call(f"http://{host}:{port}", "instance", timeout=1)
            except (OSError, ValueError):
                continue
            pid = info.get("pid")
            if pid == launched.pid or (listening is not None and listening.get(port) == pid
                                       and _is_child(pid, launched.pid)):
                return {**info, "base": f"http://{host}:{port}"}
        time.sleep(0.5)
    raise RuntimeError(f"no plugin answered within {wait:.0f}s")


def _is_child(pid: int, parent: int) -> bool:
    if win32 is None:
        try:
            with open(f"/proc/{pid}/stat", encoding="ascii") as handle:
                return int(handle.read().rsplit(")", 1)[1].split()[1]) == parent
        except (OSError, ValueError, IndexError):
            return False
    import ctypes
    from ctypes import wintypes

    class Entry(ctypes.Structure):
        _fields_ = [("dwSize", wintypes.DWORD), ("cntUsage", wintypes.DWORD),
                    ("th32ProcessID", wintypes.DWORD), ("th32DefaultHeapID", ctypes.c_size_t),
                    ("th32ModuleID", wintypes.DWORD), ("cntThreads", wintypes.DWORD),
                    ("th32ParentProcessID", wintypes.DWORD), ("pcPriClassBase", ctypes.c_long),
                    ("dwFlags", wintypes.DWORD), ("szExeFile", ctypes.c_char * 260)]

    kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
    kernel32.CreateToolhelp32Snapshot.restype = wintypes.HANDLE
    kernel32.CloseHandle.argtypes = [wintypes.HANDLE]
    snapshot = kernel32.CreateToolhelp32Snapshot(0x2, 0)
    try:
        entry = Entry()
        entry.dwSize = ctypes.sizeof(Entry)
        ok = kernel32.Process32First(snapshot, ctypes.byref(entry))
        while ok:
            if entry.th32ProcessID == pid:
                return entry.th32ParentProcessID == parent
            ok = kernel32.Process32Next(snapshot, ctypes.byref(entry))
    finally:
        kernel32.CloseHandle(snapshot)
    return False


def jdk_tool(pid: int, name: str) -> Optional[str]:
    if win32 is not None:
        argv = win32.command_line(pid) or []
        exe = argv[0] if argv else ""
    else:
        try:
            exe = os.readlink(f"/proc/{pid}/exe")
        except OSError:
            exe = ""
    if exe:
        candidate = Path(exe).parent / (name + (".exe" if win32 is not None else ""))
        if candidate.is_file():
            return str(candidate)
    return shutil.which(name)


def heap_kb(jstat: Optional[str], pid: int) -> Dict[str, float]:
    if not jstat:
        return {}
    try:
        out = subprocess.run([jstat, "-gc", str(pid)], capture_output=True, text=True, timeout=30).stdout
        names, values = [line.split() for line in out.strip().splitlines()[:2]]
        row = dict(zip(names, (float(v.replace(",", ".")) if v != "-" else 0.0 for v in values)))
    except (OSError, ValueError, subprocess.SubprocessError):
        return {}
    return {
        "heap_committed": row.get("S0C", 0) + row.get("S1C", 0) + row.get("EC", 0) + row.get("OC", 0),
        "heap_used": row.get("S0U", 0) + row.get("S1U", 0) + row.get("EU", 0) + row.get("OU", 0),
        "metaspace": row.get("MU", 0),
        "young_gcs": row.get("YGC", 0),
        "full_gcs": row.get("FGC", 0),
    }


def workload(base: str, decompile: int, page: int) -> Dict[str, float]:
    """`page` is the hits per search call; the MCP tools ask for 50 (xrefs: 20), 0 = all."""
    timings = {}
    errors: List[str] = []

    def run(path: str, params: dict) -> dict:
        answer = call(base, path, params)
        if isinstance(answer, dict) and "error" in answer:
            errors.append(f"{path} {params.get('class_name', '')}: {str(answer['error'])[:100]}")
        return answer

    started = time.monotonic()
    items = run("all-classes", {"offset": 0, "limit": 0}).get("classes", [])
    classes = [item.get("name", "") if isinstance(item, dict) else str(item) for item in items]
    if not classes:
        raise RuntimeError("the workspace has no classes")
    step = max(1, len(classes) // max(1, decompile))
    picks = classes[::step][:decompile]
    timings["list"] = time.monotonic() - started

    mark = time.monotonic()
    source_chars = 0
    for name in picks:
        source = run("class-source", {"class_name": name})
        source_chars += len(str(source.get("text") or "")) if isinstance(source, dict) else 0
        run("methods-of-class", {"class_name": name})
        run("bytecode-of-class", {"class_name": name})
    timings["decompile"] = time.monotonic() - mark
    timings["source_chars"] = source_chars

    mark = time.monotonic()
    xref_page = 0 if page == 0 else max(1, page * 2 // 5)
    run("search/strings", {"pattern": "http", "regex": "false", "case_sensitive": "false",
                           "offset": 0, "limit": page})
    run("search/instructions", {"opcode": "INVOKESTATIC", "operand": "", "class_filter": "",
                                "offset": 0, "limit": page})
    run("search/members", {"pattern": "", "offset": 0, "limit": page})
    for name in picks[:5]:
        run("xrefs-to-class", {"class_name": name, "offset": 0, "limit": xref_page})
    timings["search"] = time.monotonic() - mark
    timings["total"] = time.monotonic() - started
    timings["errors"] = len(errors)
    for line in errors[:3]:
        print(f"    error: {line}", flush=True)
    return timings


def stop(pid: int, launched: subprocess.Popen) -> None:
    if win32 is not None:
        win32.terminate(pid, 10.0)
    else:
        try:
            os.kill(pid, signal.SIGTERM)
        except OSError:
            pass
    try:
        launched.wait(timeout=15)
    except subprocess.TimeoutExpired:
        launched.kill()
        launched.wait(timeout=5)


def run_config(name: str, flags: str, args: argparse.Namespace) -> dict:
    data_dir = Path(tempfile.mkdtemp(prefix=f"recaf-mem-{name}-"))
    jvm = shlex.split(flags) + (["-XX:NativeMemoryTracking=summary"] if args.nmt else [])
    command = [args.java, *jvm, "-jar", args.recaf_jar, "--headless", "--idle",
               "-r", args.plugins_dir, "-d", str(data_dir)]
    env = {**os.environ, "RECAF_MCP_PORT": str(args.port)}
    log = open(data_dir / "recaf.log", "wb")
    extra = ({"creationflags": 0x00004000 | 0x08000000} if win32 is not None
             else {"preexec_fn": lambda: os.nice(10)})
    print(f"[{name}] {' '.join(shlex.split(flags)) or '(no flags)'}", flush=True)
    launched = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=log, stderr=log,
                                env=env, **extra)
    result = {"name": name, "flags": flags, "phases": {}}
    pid = launched.pid
    sampler = None
    try:
        begin = time.monotonic()
        plugin = find_plugin("127.0.0.1", args.port, launched, args.start_wait)
        pid, base = plugin["pid"], plugin["base"]
        result["startup_s"] = time.monotonic() - begin
        jstat, jcmd = jdk_tool(pid, "jstat"), jdk_tool(pid, "jcmd")
        sampler = Sampler(pid)
        sampler.start()

        def phase(label: str, settle: float = 2.0) -> None:
            time.sleep(settle)
            private, ws = memory_kb(pid)
            heap = heap_kb(jstat, pid)
            result["phases"][label] = {"private": private, "ws": ws, **heap}
            line = f"[{name}]   {label:<8} private {private / 1024:7.0f} MB  ws {ws / 1024:7.0f} MB"
            if heap:
                line += (f"  heap {heap['heap_used'] / 1024:5.0f}/{heap['heap_committed'] / 1024:5.0f} MB"
                         f"  meta {heap['metaspace'] / 1024:4.0f} MB  gc {heap['young_gcs']:.0f}+{heap['full_gcs']:.0f}")
            print(line, flush=True)

        phase("started", 3.0)
        mark = time.monotonic()
        opened = call(base, "workspace/open", body={"path": args.input})
        if "error" in opened:
            raise RuntimeError(f"open failed: {opened['error']}")
        result["open_s"] = time.monotonic() - mark
        phase("opened")
        result["timings"] = workload(base, args.decompile, args.page)
        phase("worked", 0.5)
        phase("idle", args.idle)
        if args.nmt and jcmd:
            out = subprocess.run([jcmd, str(pid), "VM.native_memory", "summary", "scale=MB"],
                                 capture_output=True, text=True, timeout=60).stdout
            result["nmt"] = out
            for line in out.splitlines():
                stripped = line.strip()
                if stripped.startswith("-") and "committed=" in stripped:
                    print(f"[{name}]     {stripped}", flush=True)
        if jcmd:
            subprocess.run([jcmd, str(pid), "GC.run"], capture_output=True, timeout=120)
        phase("gc", 3.0)
        result["peak_private"], result["peak_ws"] = sampler.peak
    finally:
        if sampler is not None:
            sampler.done.set()
        stop(pid, launched)
        log.close()
        if args.keep_logs:
            print(f"[{name}]   log: {data_dir / 'recaf.log'}")
        else:
            shutil.rmtree(data_dir, ignore_errors=True)
    return result


def report(results: List[dict]) -> None:
    mb = lambda kb: f"{kb / 1024:6.0f}"
    print()
    print(f"{'config':<20}" + "".join(f"{p:>16}" for p in PHASES) + f"{'peak':>10}{'work s':>8}{'start s':>8}")
    print(f"{'':<20}" + "".join(f"{'priv/heap MB':>16}" for _ in PHASES) + f"{'priv':>10}")
    for r in results:
        cells = []
        for p in PHASES:
            ph = r["phases"].get(p, {})
            heap = ph.get("heap_committed")
            cells.append(f"{mb(ph.get('private', 0))}/{mb(heap) if heap is not None else '     -'}".rjust(16))
        print(f"{r['name']:<20}" + "".join(cells) + f"{mb(r.get('peak_private', 0)):>10}"
              f"{r.get('timings', {}).get('total', 0):8.1f}{r.get('startup_s', 0):8.1f}")
    print("\npriv = committed private memory of the Java process; heap = committed Java heap (jstat)")


def default_recaf_jar() -> Optional[str]:
    tag = "windows" if sys.platform == "win32" else ("macos" if sys.platform == "darwin" else "linux")
    for candidate in (REPO / "libs" / f"recaf-{tag}.jar", REPO / "libs" / "recaf.jar"):
        if candidate.is_file():
            return str(candidate)
    return None


def default_java() -> Optional[str]:
    exe = "java.exe" if sys.platform == "win32" else "java"
    home = os.environ.get("JAVA_HOME")
    if home and (Path(home) / "bin" / exe).is_file():
        return str(Path(home) / "bin" / exe)
    return shutil.which("java")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--input", required=True, help="jar to open in every run")
    parser.add_argument("--recaf-jar", default=default_recaf_jar())
    parser.add_argument("--plugins-dir", default=str(REPO / "build" / "libs"))
    parser.add_argument("--java", default=default_java())
    parser.add_argument("--port", type=int, default=8797, help="first plugin port to try")
    parser.add_argument("--decompile", type=int, default=30, help="classes to decompile")
    parser.add_argument("--page", type=int, default=50,
                        help="hits per search call, as the MCP tools ask (default 50; 0 = every hit)")
    parser.add_argument("--nmt", action="store_true",
                        help="turn on native memory tracking and print where the non-heap memory goes")
    parser.add_argument("--idle", type=float, default=45.0, help="seconds without calls before the idle sample")
    parser.add_argument("--start-wait", type=float, default=120.0)
    parser.add_argument("--config", action="append", default=[], metavar='NAME="FLAGS"',
                        help="flag set to measure (repeatable); default: the built-in sets")
    parser.add_argument("--only", default="", help="comma-separated built-in sets to run")
    parser.add_argument("--json", help="write the raw results here")
    parser.add_argument("--keep-logs", action="store_true")
    args = parser.parse_args()
    if not args.recaf_jar or not args.java:
        parser.error("need --recaf-jar and --java")
    args.input = str(Path(args.input).resolve())

    configs = {}
    for item in args.config:
        name, _, flags = item.partition("=")
        configs[name.strip()] = flags.strip().strip('"')
    if not configs:
        wanted = [n.strip() for n in args.only.split(",") if n.strip()] or list(DEFAULT_CONFIGS)
        configs = {n: DEFAULT_CONFIGS[n] for n in wanted}

    results = []
    for name, flags in configs.items():
        try:
            results.append(run_config(name, flags, args))
        except Exception as e:
            print(f"[{name}] FAILED: {e}", flush=True)
            results.append({"name": name, "flags": flags, "phases": {}, "error": str(e)})
        if args.json:
            Path(args.json).write_text(json.dumps(results, indent=2), encoding="utf-8")
    report(results)
    return 0 if all("error" not in r for r in results) else 1


if __name__ == "__main__":
    sys.exit(main())
