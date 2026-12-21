"""Kernel worker process and its supervisor.

The server never imports OCCT. It talks to long-lived workers over pipes (a KernelPool of them);
a timeout or crash kills the worker and the next call starts a fresh one.
"""
from __future__ import annotations

import atexit
import multiprocessing as mp
import os
import sys
import threading
import time
import traceback
from pathlib import Path


class KernelFailure(Exception):
    def __init__(self, info: dict):
        super().__init__(info.get("message", "kernel failure"))
        self.info = info


def _serve(conn, crash_file=None):
    import os
    try:
        os.dup2(2, 1)       # stdout may be an MCP stdio channel; the kernel must never write to it
    except OSError:
        pass
    if crash_file:          # a crash in OCCT's C++ writes the Python stack here: the supervisor names the call
        try:
            import faulthandler
            faulthandler.enable(open(crash_file, "w", encoding="utf-8"), all_threads=False)
        except OSError:
            pass
    from . import kernel
    from .recipes import RecipeError
    while True:
        try:
            msg = conn.recv()
        except (EOFError, KeyboardInterrupt):
            return
        op, kwargs = msg
        try:
            from .recipes import meshsolid                 # imported parts a design may read with self.reference()
            meshsolid.set_paths(kwargs.pop("_refs", None))
            from . import marks                            # label text, revision and nozzle for designs with marks
            marks.set_context(kwargs.pop("_mark", None))
            prog = kwargs.pop("_progress", False)            # True: stage meshes too; "events": feature events only
            kernel.PROGRESS = (lambda d: conn.send(("progress", d))) if prog else None
            kernel.PROGRESS_MESH = prog is True
            from . import featureprog                     # feature budgets stretch with the call's timeout under load
            featureprog.STRETCH = float(kwargs.pop("_stretch", 1.0) or 1.0)
            _trace(op, "start", kwargs)
            conn.send(("ok", kernel.OPS[op](**kwargs)))
            _trace(op, "end", kwargs)
            try:
                kernel.trim_if_large()                   # a large model is not kept by an idle worker (WORKER_MB)
            except Exception:                            # noqa: BLE001 - housekeeping after the reply, never a second one
                pass
        except RecipeError as e:
            conn.send(("recipe_error", e.public()))
        except Exception as e:  # report, keep serving
            conn.send(("error", {"message": f"{type(e).__name__}: {e}", "trace": traceback.format_exc()[-1500:]}))


def _trace(op: str, what: str, kwargs: dict) -> None:
    """FORM_KERNEL_TRACE=<file>: one line per op start and end with the worker's memory (diagnostics, off by
    default; the Linux interface jobs print its last lines when the runner is short of memory)."""
    import os
    path = os.environ.get("FORM_KERNEL_TRACE")
    if not path:
        return
    try:
        rss = 0
        with open("/proc/self/statm") as fh:
            rss = int(fh.read().split()[1]) * os.sysconf("SC_PAGE_SIZE") // (1 << 20)
    except Exception:                                    # noqa: BLE001 - not Linux: no figure
        pass
    try:
        with open(path, "a", encoding="utf-8") as fh:
            fh.write(f"{time.strftime('%H:%M:%S')}.{int(time.time() * 1000) % 1000:03d} pid {os.getpid()} {op} {what} "
                     f"{rss} MB {str(kwargs.get('recipe_id') or '')[:40]} tol={kwargs.get('tol')} "
                     f"key={str(kwargs.get('key') or '')[:16]}\n")
    except OSError:
        pass


def _trace_pick(op: str, i: int, queued: float, key, busy, running) -> None:
    """FORM_KERNEL_TRACE: which worker a call was given, how long it queued and what the others were doing."""
    try:
        with open(os.environ["FORM_KERNEL_TRACE"], "a", encoding="utf-8") as fh:
            fh.write(f"{time.strftime('%H:%M:%S')} pool {op} -> worker {i} queued {queued:.1f} s busy={busy} "
                     f"building={ {k: v[:12] for k, v in running.items()} } key={str(key or '')[:16]}\n")
    except (OSError, KeyError):
        pass


def limit_text(timeout: float, info: dict | None) -> str:
    """How a kernel time limit was made, said plainly: "(limit 243 s: 180 s on a quiet machine, ×1.35 for the load;
    queued 12 s for a free kernel worker)"."""
    info = info or {}
    base, stretch, queued = info.get("base"), float(info.get("stretch") or 1.0), float(info.get("queued") or 0.0)
    machine = float(info.get("machine") or 1.0)
    parts = []
    if base is not None and stretch > 1.001:
        parts.append(f"{float(base):.0f} s on a quiet machine, ×{stretch:.2f} for the load")
    elif base is not None and info.get("why"):
        parts.append(str(info["why"]))
    if machine > 1.001:
        parts.append(f"×{machine:.1f} for this machine")
    t = f" (limit {timeout:.0f} s" + (": " + "; ".join(parts) if parts else "")
    if queued >= 0.5:
        t += f"; it waited {queued:.0f} s in the queue for a free kernel worker first"
    return t + ")"


FEATURE_GRACE = 10.0       # a feature still running this long past its budget is a hang in C++: stop the kernel


def crash_site(text: str) -> dict | None:
    """The call a kernel crash happened in, from the stack faulthandler wrote: {"op": the innermost function and file,
    "via": the first form.craft helper on the way, "line"/"code": the design source line that called it}. None when
    the text has no stack."""
    import re
    frames = re.findall(r'File "([^"]+)", line (\d+) in (\S+)', text or "")
    if not frames:
        return None
    path, line, fn = frames[0]                     # faulthandler lists the most recent call first
    out = {"op": f"{fn} ({path.replace(chr(92), '/').rsplit('/', 1)[-1]}:{line})"}
    for p, ln, f in frames:
        q = p.replace("\\", "/")
        if "/form/craft/" in q and "via" not in out:
            out["via"] = f"craft.{f}"
        if "/.sources/" in q:
            out["line"] = int(ln)
            try:
                with open(p, encoding="utf-8") as fh:
                    out["code"] = fh.read().splitlines()[int(ln) - 1].strip()[:160]
            except (OSError, IndexError):
                pass
            break
    return out


def crash_text(site: dict | None) -> str:
    if not site:
        return ""
    t = f" It crashed in {site['op']}" + (f", called from {site['via']}" if site.get("via") else "")
    if site.get("line"):
        t += f", at line {site['line']} of the design source" + (f": `{site['code']}`" if site.get("code") else "")
    return t + "."


def _problem(kind: str, op: str, text: str = "") -> None:
    """A kernel crash or timeout for the problem reports (form/crash.py): the op, and Form Studio's own frames of the
    stack faulthandler wrote. Never raises."""
    try:
        from . import crash
        crash.record_kernel(kind, op, text)
    except Exception:                                  # noqa: BLE001
        pass


def _mark_hang(running: dict | None, info: dict) -> None:
    """Write down the feature that hung or crashed the kernel (form/featureprog.py hang_path), so its next build
    leaves it out at once."""
    f = (running or {}).get("hang_file")
    if not f:
        return
    import json
    import os
    try:
        tmp = f + ".tmp"
        with open(tmp, "w", encoding="utf-8") as fh:
            json.dump({**{k: info[k] for k in ("feature", "s", "budget", "kind") if k in info}, "ts": time.time()}, fh)
        os.replace(tmp, f)
    except OSError:
        pass


def _close_at_exit(pool) -> None:
    """Shut the pool down when the interpreter exits, before multiprocessing's own exit handler runs. A job thread
    (a daemon) that is still building at exit would otherwise start a new worker after multiprocessing had ended the
    others; Python then waits at exit for its resource tracker, which waits for that worker, which waits for its
    parent: the process never ends (a test module hung that way about one run in six, the rest of its run done).
    Registered after multiprocessing.util is imported, so it runs first (atexit is last in, first out); a weak
    reference, so a pool that is gone is not kept alive for it."""
    import atexit
    import multiprocessing.util  # noqa: F401  (registers multiprocessing's exit handler before this one)
    import weakref
    ref = weakref.ref(pool)

    def close():
        p = ref()
        if p is not None:
            try:
                p.shutdown()
            except Exception:                           # noqa: BLE001  exit goes on whatever a worker does
                pass
    atexit.register(close)


# Each worker's stack file (form-kernel-*.crash in the temp folder) is removed when the worker is stopped or
# replaced, and any still there when this process ends: a file per worker start was left behind for ever.
_CRASH_FILES: set = set()


def _drop(path) -> None:
    import os
    if path:
        _CRASH_FILES.discard(path)
        try:
            os.unlink(path)
        except OSError:
            pass


def _drop_all() -> None:
    for path in list(_CRASH_FILES):
        _drop(path)


atexit.register(_drop_all)


class Kernel:
    def __init__(self):
        self._ctx = mp.get_context("spawn")
        self._lock = threading.Lock()
        self._proc = None
        self._conn = None
        self.restarts = 0
        self.last_failure = None
        self._crash_file = None
        self._closed = False                       # shutdown(): no worker is started again

    def _start(self):
        import os
        import tempfile
        import uuid
        parent, child = self._ctx.Pipe()
        _drop(self._crash_file)                    # the last worker's stack file (a timeout or a stop left it)
        self._crash_file = os.path.join(tempfile.gettempdir(), f"form-kernel-{uuid.uuid4().hex[:12]}.crash")
        _CRASH_FILES.add(self._crash_file)
        if sys.platform.startswith("linux"):
            # glibc gives each thread that allocates its own heap (OCCT meshes faces on every core): what one call
            # frees is then kept per heap, and a worker meshing a lattice's facets grew past 14 GB on a 16 GB runner.
            # Two heaps keep what is freed reusable. Read once at start, so set before the worker exists.
            os.environ.setdefault("MALLOC_ARENA_MAX", "2")
        self._proc = self._ctx.Process(target=_serve, args=(child, self._crash_file), daemon=True, name="form-kernel")
        self._stopped = False                      # set by stop(): an ending we asked for is not a crash
        self._proc.start()
        child.close()
        self._conn = parent

    def _kill(self, why: str):
        self.restarts += 1
        self.last_failure = {"when": time.time(), "why": why}
        try:
            if self._proc and self._proc.is_alive():
                self._proc.kill()
                self._proc.join(2)
        finally:
            self._proc = self._conn = None

    def call(self, op: str, timeout: float = 60, on_progress=None, _limit: dict | None = None, _cancel=None, **kwargs):
        """Run one kernel op. timeout covers the whole call; on_progress(dict) receives the op's progress reports.
        _limit: how the timeout was made, for the message when it runs out ({"base": quiet-machine seconds,
        "stretch": factor for the load, "queued": seconds waited for a worker}). _cancel(): True when the work is no
        longer wanted (a superseded export): the worker is stopped and the call fails as "cancelled"."""
        why = kwargs.pop("_why", None)
        if _limit is None:
            _limit = {"base": timeout, "stretch": 1.0, "queued": 0.0, "why": why}
        with self._lock:
            if self._closed:
                raise KernelFailure({"kind": "closed", "message": "Form Studio is closing: the geometry kernel is stopped.",
                                     "hint": "Nothing was saved from that attempt. Your last committed revision is intact."})
            if _cancel is not None:                    # cancelled while it waited for a worker: never send it
                try:
                    gone = bool(_cancel())
                except Exception:                      # noqa: BLE001 - a broken check never stops the work
                    gone = False
                if gone:
                    raise KernelFailure({"kind": "cancelled", "message": f"Stopped {op} before it started: newer "
                                         "work replaced it.", "hint": "Nothing was saved from that attempt."})
            if self._proc is None or not self._proc.is_alive():
                self._start()
            try:
                if on_progress is not None:
                    kwargs.setdefault("_progress", True)
                else:
                    kwargs.pop("_progress", None)
                self._conn.send((op, kwargs))
                t_start = time.monotonic()
                end = t_start + timeout
                running = None                         # the feature the kernel is building now (featureprog events)
                fdead = None                           # when that feature is past its budget and the grace
                while True:
                    lim = end if fdead is None else min(end, fdead)
                    if _cancel is not None:                # look for a cancel at least once a second
                        lim = min(lim, time.monotonic() + 1.0)
                    if not self._conn.poll(max(0.0, lim - time.monotonic())):
                        now = time.monotonic()
                        if _cancel is not None and now < min(end, fdead or end):
                            try:
                                stop = bool(_cancel())
                            except Exception:          # noqa: BLE001 - a broken check never stops the work
                                stop = False
                            if not stop:
                                continue
                            self._kill(f"{op}: cancelled after {now - t_start:.0f} s")
                            raise KernelFailure({"kind": "cancelled", "message": f"Stopped {op} after "
                                                 f"{now - t_start:.0f} s: newer work replaced it.",
                                                 "hint": "Nothing was saved from that attempt."})
                        if now < min(end, fdead or end):
                            continue
                        hang = None
                        if running is not None:
                            hang = {"feature": running.get("feature", ""), "s": round(now - running["t"], 1),
                                    "budget": running.get("budget"), "i": running.get("i"), "kind": "kill"}
                        feature_hung = hang is not None and fdead is not None and fdead <= now
                        if feature_hung:
                            # only a feature past its own budget and grace hung; a whole call that ran out of time
                            # while an innocent feature was mid-way says nothing about that feature
                            _mark_hang(running, hang)
                        if feature_hung:
                            self._kill(f"{op}: feature {hang['feature']} ran {hang['s']:g} s, past its "
                                       f"{hang['budget']} s budget")
                            msg = (f"Feature {hang['feature']} did not finish: the geometry kernel was stopped after "
                                   f"{hang['s']:g} s (its budget is {hang['budget']} s) and restarted.")
                        else:
                            self._kill(f"{op} exceeded {timeout:g} s")
                            msg = f"The geometry kernel did not finish {op} in {now - t_start:.0f} s" + \
                                limit_text(timeout, _limit) + " and was restarted." + \
                                (f" It was building {hang['feature']} ({hang['s']:g} s on it)." if hang else "")
                        _problem("kernel_timeout", op)
                        raise KernelFailure({"kind": "timeout", "message": msg,
                                             "elapsed_s": round(now - t_start, 1), "limit_s": round(timeout, 1),
                                             **({"queued_s": round(float(_limit.get("queued") or 0), 1)}
                                                if _limit else {}),
                                             "hint": "Nothing was saved from that attempt. Your last committed revision is intact.",
                                             **({"feature": hang["feature"], "hang": hang} if hang else {})})
                    status, payload = self._conn.recv()
                    if status != "progress":
                        break
                    if isinstance(payload, dict) and payload.get("kind") == "feature_start":
                        running = {**payload, "t": time.monotonic()}
                        b = payload.get("budget")
                        fdead = running["t"] + float(b) + max(FEATURE_GRACE, 0.25 * float(b)) \
                            if isinstance(b, (int, float)) and b > 0 else None
                    elif isinstance(payload, dict) and payload.get("kind") == "feature_done":
                        running = fdead = None
                    if isinstance(payload, dict) and payload.get("kind") in ("feature_start", "feature_done", "op_progress"):
                        from . import progress           # what the person waits on: this feature (form/progress.py)
                        progress.feature(payload)
                    if on_progress is not None:
                        try:
                            on_progress(payload)
                        except Exception:
                            pass
            except (EOFError, BrokenPipeError, ConnectionResetError, OSError):
                cf = self._crash_file
                self._kill(f"{op} crashed the kernel process")
                site = None
                if cf:
                    import os
                    try:
                        with open(cf, encoding="utf-8", errors="replace") as fh:
                            crash_stack = fh.read()
                            site = crash_site(crash_stack)
                    except OSError:
                        pass
                    _drop(cf)
                    if self._crash_file == cf:
                        self._crash_file = None
                r = locals().get("running")
                hang = None
                if r:
                    hang = {"feature": r.get("feature", ""), "s": round(time.monotonic() - r["t"], 1),
                            "budget": r.get("budget"), "i": r.get("i"), "kind": "crash"}
                    _mark_hang(r, hang)
                if site and hang:
                    hang["site"] = site
                if not (self._closed or getattr(self, "_stopped", False)):     # stopped on purpose: not a problem
                    _problem("kernel_crash", op, locals().get("crash_stack") or "")
                raise KernelFailure({"kind": "crash", "message": "The geometry kernel stopped unexpectedly and was restarted."
                                     + (f" It was building {hang['feature']} ({hang['s']:g} s on it)." if hang else "")
                                     + crash_text(site),
                                     **({"site": site} if site else {}),
                                     "hint": "Nothing was saved from that attempt. Your last committed revision is intact.",
                                     **({"feature": hang["feature"], "hang": hang} if hang else {})})
        if status == "ok":
            return payload
        payload["kind"] = "recipe" if status == "recipe_error" else "internal"
        raise KernelFailure(payload)

    def stop(self):
        """End the worker now, also while a call is waiting on it (that call then fails as a crash). Never waits for
        the lock: at exit the warm-up ping can hold it for as long as the CAD kernel takes to import."""
        proc = self._proc
        self._stopped = True
        if proc is not None and proc.is_alive():
            proc.kill()
            proc.join(5)
        if self._lock.acquire(timeout=1):
            try:
                if self._proc is proc:
                    self._proc = self._conn = None
                    _drop(self._crash_file)        # its stack file goes with it
                    self._crash_file = None
            finally:
                self._lock.release()

    def shutdown(self):
        """End the worker for good: the app is closing. A call that arrives later (a job still running in a thread)
        is refused instead of starting a new worker, which would outlive the app's last moments: at interpreter
        exit Python waits for multiprocessing's resource tracker, and that waits for every process that was started
        with it, so one late worker kept the app from ever ending (a journey on Linux stood 15 minutes)."""
        self._closed = True
        self.stop()
        # a call that was starting a worker as stop() ran: wait for it (the start holds the lock), then end that
        # worker too. A process that exits while a thread is half-way through starting a worker leaves a child that
        # waits for its parent for ever, and on Linux the parent then waits for that child at exit: neither ends
        # (the `form` command, the MCP server and the app all hung this way when they were closed at that moment)
        if self._lock.acquire(timeout=60):
            try:
                proc = self._proc
                if proc is not None and proc.is_alive():
                    proc.kill()
                    proc.join(5)
                self._proc = self._conn = None
                _drop(self._crash_file)
                self._crash_file = None
            finally:
                self._lock.release()

    def alive(self) -> bool:
        return self._proc is not None and self._proc.is_alive()


def default_workers(cfg: dict | None = None) -> int:
    """How many kernel processes may run at once: FORM_KERNEL_WORKERS, or [kernel] workers in studio.toml, else one
    per performance core up to 4 (each worker holds its own OCCT and model cache, a few hundred MB)."""
    import os
    for v in (os.environ.get("FORM_KERNEL_WORKERS"), ((cfg or {}).get("kernel") or {}).get("workers")):
        try:
            if v not in (None, "", "auto"):
                return max(1, min(16, int(v)))
        except (TypeError, ValueError):
            pass
    n = 0
    try:                                                   # macOS: performance cores, not the efficiency ones
        import subprocess
        out = subprocess.run(["sysctl", "-n", "hw.perflevel0.physicalcpu"], capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=2)
        n = int(out.stdout.strip() or 0)
    except Exception:
        n = 0
    if n <= 0:
        n = (os.cpu_count() or 2) // 2
    return max(1, min(4, n))


LOAD_STRETCH = 0.35        # extra share of a timeout per other busy worker: a helmet exemplar builds in 163 s alone
                           # and 268 s with four workers busy (+21% per extra worker); 0.35 leaves a margin over that


def _load_stretch(busy: int, size: int = 4, load: float | None = None) -> float:
    import os
    others = max(0, int(busy) - 1)
    try:
        load = os.getloadavg()[0] if load is None else float(load)
        per = max(1.0, (os.cpu_count() or 4) / max(1, size))  # cores a worker has when the pool is full
        others = max(others, int(load / per) - 1)
    except (OSError, AttributeError, ValueError):
        pass
    return 1.0 + LOAD_STRETCH * min(3, others)


def scaled_timeout(timeout: float, busy: int, size: int = 4, load: float | None = None,
                   root: Path | str | None = None) -> float:
    """A kernel call's timeout under load and on this machine. busy: workers of this pool running now, this call
    included. load: the machine's one-minute load average (default: read it), which also counts the other pools (each
    MCP server runs its own) and other programs. The quiet-machine timeout is scaled by the machine factor and
    stretched by LOAD_STRETCH for every other worker that competes for the cores, up to 3 others."""
    from . import speed
    return float(timeout) * speed.factor(root) * _load_stretch(busy, size, load)


class KernelPool:
    """Several kernel workers, so independent builds run at the same time instead of queueing behind one process.

    Same interface as Kernel (call, stop, restarts, last_failure). A call goes to an idle worker; a call with a `key`
    (a built model's cache key) prefers the worker that built that key last, because each worker keeps its own cache
    of built models: a view followed by a summary, a selection or an export of the same design does not build it
    twice. Workers start on demand, so one call at a time never starts more than one. A worker that times out or
    crashes is restarted on its own; the others keep their caches."""

    AFFINITY = 64                                      # keys remembered per worker

    def __init__(self, size: int | None = None, cfg: dict | None = None):
        self.size = size or default_workers(cfg)
        data_dir = ((cfg or {}).get("data") or {}).get("dir")
        self._root = Path(data_dir) if data_dir else None
        self._cv = threading.Condition()
        self._workers: list[Kernel] = []
        self._busy: set[int] = set()
        self._keys: list[list[str]] = []
        self._running: dict[int, str] = {}             # worker -> the key it is building now (not one it reads)
        self._closed = False
        self._want = 0                                 # interactive calls waiting for any free worker now
        self._here = threading.local()                 # per calling thread: what its own last call waited
        _close_at_exit(self)

    @property
    def last_queued(self) -> float:
        """Seconds the calling thread's last call waited for a free worker (per thread: concurrent calls never read
        each other's queue time, so the timings learned from them stay right)."""
        return float(getattr(self._here, "queued", 0.0) or 0.0)

    @last_queued.setter
    def last_queued(self, v: float) -> None:
        self._here.queued = float(v or 0.0)

    @property
    def restarts(self) -> int:
        return sum(w.restarts for w in self._workers)

    @property
    def last_failure(self):
        fails = [w.last_failure for w in self._workers if w.last_failure]
        return max(fails, key=lambda f: f["when"]) if fails else None

    def status(self) -> dict:
        with self._cv:
            return {"size": self.size, "started": sum(1 for w in self._workers if w.alive()), "busy": len(self._busy),
                    "restarts": self.restarts}

    def _add(self) -> int:
        self._workers.append(Kernel())
        self._workers[-1]._closed = self._closed
        self._keys.append([])
        return len(self._workers) - 1

    def warm(self) -> None:
        """Start every worker the pool may use, one after another (the app calls this in the background after its
        first answer). A call that finds every running worker busy otherwise starts a new one and waits for it: a
        rollback dragged while another study ran waited 2.5 s on a Windows runner for a worker to import the kernel."""
        with self._cv:
            if self._closed:
                return
            while len(self._workers) < self.size:
                self._add()
            workers = list(self._workers)
        for w in workers:
            if self._closed:
                return
            if not w.alive():
                try:
                    w.call("ping", timeout=120)
                except Exception:                        # noqa: BLE001 - started again by the next call that needs it
                    pass

    # Work that reads a built model for minutes (a proof, an export, the checks of a 257-solid assembly) does not make
    # another call for the same model wait for it: a build of that model goes to another worker at once. Waiting is
    # only worth it for a build, which ends with the model in that worker's cache.
    LONG_READS = ("prove", "export", "analyse", "mass", "dfm")

    # What a person waits for on screen: a design's view as it opens (and a preview), a click on the model, a dimension
    # dragged, the lattice drawn in Check. One of them waiting for a worker goes before the background work (exports,
    # checks, studies) waiting beside it, and when every worker is busy it takes the interactive lane: one worker
    # beyond the pool, never given to background work. A gyroid block's view on a Windows runner waited past 155 s
    # while the pool's workers read models for the checks and the exports (12-04).
    INTERACTIVE = ("view", "select", "probe", "lattice_view", "drag_face", "drag_handles", "dim_param", "model_pick")

    def _pick(self, key: str | None, hold: bool = True, urgent: bool = False) -> int:
        """Index of the worker for this call, marked busy; waits while every worker is busy. urgent: an INTERACTIVE
        call (see there)."""
        with self._cv:
            wanting = False

            def want(on: bool) -> None:
                nonlocal wanting
                if on != wanting:
                    self._want += 1 if on else -1
                    wanting = on
            try:
                while True:
                    # the interactive lane (index self.size and beyond) is only an urgent call's
                    usable = len(self._workers) if urgent else min(len(self._workers), self.size)
                    idle = [i for i in range(usable) if i not in self._busy]
                    if not urgent and self._want and len(idle) + max(0, self.size - len(self._workers)) <= self._want:
                        self._cv.wait()                # a worker that frees goes to the interactive call waiting
                        continue
                    if key and key in self._running.values():
                        # the same model is being built on another worker right now: wait for it and take that worker
                        # (its cache then has the model), instead of building it a second time beside it. A lattice
                        # design's view asked for twice as it opened was built on two workers at once, 20 s each on a
                        # Mac and past the journey's 154 s on a Windows runner
                        want(False)
                        self._cv.wait()
                        continue
                    own = [i for i, ks in enumerate(self._keys) if key and key in ks and i < usable]
                    if own and own[-1] in idle:
                        i = own[-1]
                        break
                    if own and not idle and len(self._workers) >= self.size and not urgent:
                        self._cv.wait()                # the worker that has it is busy, and so is every other
                        continue
                    warm = [j for j in idle if self._workers[j].alive()]
                    if warm:                           # an idle worker that is already running
                        i = warm[0]
                        break
                    if len(self._workers) < self.size:
                        i = self._add()
                        break
                    if idle:
                        i = idle[0]
                        break
                    if urgent and len(self._workers) == self.size:
                        i = self._add()                # every worker busy: the interactive lane
                        break
                    want(urgent)
                    self._cv.wait()
            finally:
                if wanting:
                    self._want -= 1
                    self._cv.notify_all()
            self._busy.add(i)
            if key:
                ks = self._keys[i]
                # held only while it is built: a worker that has the model in its cache already is reading it (a study,
                # a check, a drawing, for minutes), and another call for it takes the next worker instead of waiting
                # behind that read. Every Bench study of one design queued behind one worker otherwise, and a
                # build's exports waited for a 3-axis CAM study (every_action)
                if hold and key not in ks:
                    self._running[i] = key
                if key in ks:
                    ks.remove(key)
                ks.append(key)
                del ks[:-self.AFFINITY]
            return i

    def _done(self, i: int) -> None:
        with self._cv:
            self._busy.discard(i)
            self._running.pop(i, None)
            self._cv.notify_all()

    def call(self, op: str, timeout: float = 60, on_progress=None, **kwargs):
        """Run one kernel op on a free worker (see Kernel.call). The timeout is the time the op needs on a quiet
        machine; it is stretched by how many workers are busy at the same time (scaled_timeout), so a heavy build
        does not time out only because three others run beside it."""
        key = kwargs.get("key") if isinstance(kwargs.get("key"), str) else None
        why = kwargs.pop("_why", None)
        cancel = kwargs.pop("_cancel", None)
        from . import progress
        t_q = time.monotonic()
        progress.queued(True)
        try:
            i = self._pick(key, hold=op not in self.LONG_READS, urgent=op in self.INTERACTIVE)
        finally:
            progress.queued(False)
        queued = time.monotonic() - t_q
        with self._cv:
            busy = len(self._busy)
            seen = (sorted(self._busy), dict(self._running)) if os.environ.get("FORM_KERNEL_TRACE") else None
        if seen:
            _trace_pick(op, i, queued, key, *seen)
        from . import speed
        machine = speed.factor(self._root)
        stretch = _load_stretch(busy, self.size)
        feature_stretch = machine * stretch
        if feature_stretch > 1.0:
            kwargs["_stretch"] = feature_stretch     # feature budgets in the worker scale by machine and load
        self.last_queued = queued
        try:
            return self._workers[i].call(op, timeout=timeout * stretch, on_progress=on_progress,
                                         _limit={"base": timeout, "stretch": stretch, "machine": machine,
                                                 "queued": queued, "why": why},
                                         _cancel=cancel, **kwargs)
        except KernelFailure as e:
            if e.info.get("kind") in ("timeout", "crash", "cancelled"):
                with self._cv:
                    self._keys[i].clear()          # the restarted worker starts with an empty cache
            raise
        finally:
            self._done(i)

    def warm(self, n: int | None = None, timeout: float = 120) -> int:
        """Start up to n workers (default: all) at once, so a batch of builds does not pay for the CAD kernel's import
        one worker after another. Returns how many are running."""
        n = min(self.size, n or self.size)
        with self._cv:
            while len(self._workers) < n:
                self._add()
            cold = [i for i in range(n) if i not in self._busy and not self._workers[i].alive()]
            self._busy.update(cold)

        def ping(i):
            try:
                self._workers[i].call("ping", timeout=timeout)
            except Exception:
                pass
            finally:
                self._done(i)
        ts = [threading.Thread(target=ping, args=(i,), daemon=True, name=f"form-kernel-warm-{i}") for i in cold]
        for t in ts:
            t.start()
        for t in ts:
            t.join(timeout + 5)
        return sum(1 for w in self._workers if w.alive())

    def map(self, op: str, calls: list[dict], timeout: float = 120) -> list:
        """Run op once per kwargs dict in calls, in parallel over the pool; results in order. A failed call's slot
        holds its KernelFailure (returned, not raised: the caller decides what a failure means)."""
        from concurrent.futures import ThreadPoolExecutor
        out: list = [None] * len(calls)

        def one(j):
            try:
                out[j] = self.call(op, timeout=timeout, **calls[j])
            except KernelFailure as e:
                out[j] = e
        if calls:
            with ThreadPoolExecutor(max_workers=max(1, min(self.size, len(calls)))) as ex:
                list(ex.map(one, range(len(calls))))
        return out

    def stop(self):
        """End every worker now (calls still waiting on one fail as a crash); the next call starts fresh ones."""
        for w in list(self._workers):
            try:
                w.stop()
            except Exception:
                pass
        with self._cv:
            self._keys = [[] for _ in self._workers]
            self._cv.notify_all()

    def shutdown(self):
        """End every worker for good (the app is closing): later calls are refused, none starts a worker again."""
        self._closed = True
        for w in list(self._workers):
            try:
                w.shutdown()
            except Exception:
                pass
        with self._cv:
            self._keys = [[] for _ in self._workers]
            self._cv.notify_all()
