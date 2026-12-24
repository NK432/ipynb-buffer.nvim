"""Jupyter-server client for ipynb-buffer.nvim.

Runs with a Python that has jupyter_server. The kernel may use another one, which needs only ipykernel.
  * Reuses that Python's Jupyter server, or starts one (127.0.0.1, random token, detached, so it
    outlives Neovim and JupyterLab in the browser can open the same kernel). Idle kernels are
    culled after 1 h and the server exits after 2 h without activity.
  * Opens a session for the notebook through the REST API (same kernel as the browser would get),
    then talks to that kernel over ZeroMQ using the server's connection file.

JSON lines:
  argv  : bridge.py <notebook path> <kernel python>
  argv  : bridge.py --stop <notebook>   (shut the server down)
  stdin : {"op": "exec", "id": N, "code": "..."} | {"op": "interrupt"} | {"op": "restart"} | {"op": "shutdown"}
  stdout: {"ev": "ready", "url": <browser url>, "kernel": id} | {"ev": "count", "id", "n"}
          {"ev": "out", "id", "output": <nbformat output>} | {"ev": "clear", "id"}
          {"ev": "done", "id"} | {"ev": "stopped", "msg"?} | {"ev": "fatal", "msg"}
"""
import hashlib, json, os, secrets, subprocess, sys, threading, time, urllib.request

lock = threading.Lock()


def send(obj):
    with lock:
        sys.stdout.write(json.dumps(obj) + "\n"); sys.stdout.flush()


def fatal(msg):
    send({"ev": "fatal", "msg": msg}); sys.exit(1)


try:
    from jupyter_client import BlockingKernelClient
    from jupyter_core.paths import jupyter_runtime_dir
    import jupyter_server  # noqa: F401
except ImportError as e:
    fatal(f"{sys.executable}: {e}  (pip install jupyterlab)")

STOP = sys.argv[1] == "--stop"  # bridge.py --stop <notebook>: shut the server down and exit
NOTEBOOK = os.path.abspath(sys.argv[2 if STOP else 1])
HOME = os.path.expanduser("~")
ROOT = HOME if NOTEBOOK.startswith(HOME + os.sep) else "/"
STATE_DIR = os.path.join(os.environ.get("XDG_STATE_HOME", f"{HOME}/.local/state"), "ipynb-buffer.nvim")
STATE = os.path.join(STATE_DIR, hashlib.sha1(f"{sys.prefix}|{ROOT}".encode()).hexdigest()[:12] + ".json")


def api(srv, method, path, json_body=None):
    req = urllib.request.Request(
        srv["url"].rstrip("/") + path, method=method,
        data=None if json_body is None else json.dumps(json_body).encode(),
        headers={"Authorization": f"token {srv['token']}", "Content-Type": "application/json"})
    with opener.open(req, timeout=30) as r:
        body = r.read()
    return json.loads(body) if body else None


opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))  # localhost: never through a proxy


def kernelspec(python):
    """Register `python` as a kernel under a name of our own (a user's "python3" spec can point anywhere)."""
    bindir = os.path.dirname(python)
    prefix = os.path.dirname(bindir)
    name = "ipynb-buffer-" + hashlib.sha1(python.encode()).hexdigest()[:12]
    spec = {"argv": [python, "-m", "ipykernel_launcher", "-f", "{connection_file}"],
            "display_name": f"Python ({os.path.basename(prefix)})", "language": "python",
            "metadata": {"debugger": True}}
    if os.path.exists(os.path.join(prefix, "pyvenv.cfg")):  # as if activated, for !pip and friends
        spec["env"] = {"VIRTUAL_ENV": prefix, "PATH": bindir + os.pathsep + "${PATH}"}
    d = os.path.join(STATE_DIR, "jupyter", "kernels", name)
    os.makedirs(d, exist_ok=True)
    with open(os.path.join(d, "kernel.json"), "w") as f:
        json.dump(spec, f, indent=1)
    return name


def alive(srv):
    try: api(srv, "GET", "/api/status"); return True
    except Exception: return False


def server():
    try:
        srv = json.load(open(STATE))
        if alive(srv): return srv
    except (OSError, ValueError): pass
    os.makedirs(STATE_DIR, exist_ok=True)
    token = secrets.token_hex(24)
    log = open(os.path.join(STATE_DIR, "server.log"), "a")
    p = subprocess.Popen(
        [sys.executable, "-m", "jupyter_server", "--no-browser", "--ServerApp.ip=127.0.0.1",
         f"--ServerApp.root_dir={ROOT}",
         "--MappingKernelManager.cull_idle_timeout=3600", "--MappingKernelManager.cull_interval=300",
         "--ServerApp.shutdown_no_activity_timeout=7200"],
        stdout=log, stderr=log, stdin=subprocess.DEVNULL, start_new_session=True,
        env={**os.environ, "JUPYTER_TOKEN": token, "JUPYTER_PATH": os.pathsep.join(
            filter(None, [os.path.join(STATE_DIR, "jupyter"), os.environ.get("JUPYTER_PATH")]))})  # not on the command line (visible in ps)
    from jupyter_server.serverapp import list_running_servers
    for _ in range(300):  # up to 30 s
        if p.poll() is not None: fatal(f"jupyter server exited (see {STATE_DIR}/server.log)")
        for info in list_running_servers():
            if info.get("pid") == p.pid:
                srv = {"url": info["url"], "token": token, "pid": p.pid}
                if not alive(srv): break  # announced, but not accepting connections yet
                with open(os.open(STATE, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
                    json.dump(srv, f)
                return srv
        time.sleep(0.1)
    fatal("jupyter server did not start in 30 s")


if STOP:
    try:
        srv = json.load(open(STATE)); api(srv, "POST", "/api/shutdown")
        send({"ev": "stopped"})
    except (OSError, ValueError):
        send({"ev": "stopped", "msg": "no server running"})
    except Exception as e:
        send({"ev": "stopped", "msg": str(e)})
    try: os.remove(STATE)
    except OSError: pass
    sys.exit(0)

kernel = {"name": kernelspec(sys.argv[2])}
srv = server()
rel = os.path.relpath(NOTEBOOK, ROOT)
try:
    sess = api(srv, "POST", "/api/sessions", {
        "path": rel, "name": os.path.basename(rel), "type": "notebook", "kernel": kernel})
    if sess["kernel"]["name"] != kernel["name"]:  # already open with another Python: replace its kernel
        sess = api(srv, "PATCH", f"/api/sessions/{sess['id']}", {"kernel": kernel})
except Exception as e:
    fatal(f"could not open a session: {e}")
kid = sess["kernel"]["id"]


def connect():
    cf = os.path.join(jupyter_runtime_dir(), f"kernel-{kid}.json")
    for _ in range(100):
        if os.path.exists(cf): break
        time.sleep(0.1)
    kc = BlockingKernelClient(connection_file=cf); kc.load_connection_file(); kc.start_channels()
    kc.wait_for_ready(timeout=60)
    return kc


try: kc = connect()
except Exception as e: fatal(f"could not connect to kernel {kid}: {e}")
send({"ev": "ready", "kernel": kid, "url": f"{srv['url'].rstrip('/')}/lab/tree/{rel}?token={srv['token']}"})

ids = {}  # msg_id -> request id


def iopub():
    while True:
        try: msg = kc.get_iopub_msg()
        except Exception:
            time.sleep(0.2); continue
        rid = ids.get(msg["parent_header"].get("msg_id"))
        if rid is None: continue
        t, c = msg["msg_type"], msg["content"]
        if t == "execute_input":
            send({"ev": "count", "id": rid, "n": c.get("execution_count")})
        elif t == "stream":
            send({"ev": "out", "id": rid, "output": {"output_type": "stream", "name": c["name"], "text": c["text"]}})
        elif t in ("execute_result", "display_data"):
            o = {"output_type": t, "data": c.get("data", {}), "metadata": c.get("metadata", {})}
            if t == "execute_result": o["execution_count"] = c.get("execution_count")
            send({"ev": "out", "id": rid, "output": o})
        elif t == "error":
            send({"ev": "out", "id": rid, "output": {"output_type": "error", "ename": c["ename"],
                                                     "evalue": c["evalue"], "traceback": c["traceback"]}})
        elif t == "clear_output":
            send({"ev": "clear", "id": rid})
        elif t == "status" and c.get("execution_state") == "idle":
            send({"ev": "done", "id": rid})


threading.Thread(target=iopub, daemon=True).start()

for line in sys.stdin:
    try: req = json.loads(line)
    except ValueError: continue
    op = req.get("op")
    try:
        if op == "exec":
            ids[kc.execute(req["code"], allow_stdin=False, stop_on_error=False)] = req["id"]
        elif op == "interrupt":
            api(srv, "POST", f"/api/kernels/{kid}/interrupt")
        elif op == "shutdown":  # this notebook's kernel only
            api(srv, "DELETE", f"/api/sessions/{sess['id']}"); send({"ev": "stopped"}); break
        elif op == "restart":
            api(srv, "POST", f"/api/kernels/{kid}/restart"); kc.wait_for_ready(timeout=60)
            send({"ev": "ready", "kernel": kid, "url": None})
    except Exception as e:
        send({"ev": "fatal", "msg": f"{op}: {e}"})
# Neovim closed the notebook: leave the kernel to the server (like closing a browser tab);
# it is culled after an hour idle, or shut down from JupyterLab.
