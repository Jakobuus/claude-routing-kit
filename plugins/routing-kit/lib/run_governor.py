"""kit-run-governor engine: quota spent vs work delivered. See bin/kit-run-governor."""
import json, os, shlex, subprocess, sys, tempfile, time
from pathlib import Path

USAGE = "usage: kit-run-governor init|check|resume|status --contract FILE [--force|--new-budget-window]"


def die(code, msg):
    print(msg, file=sys.stderr)
    sys.exit(code)


def now():
    v = os.environ.get("KIT_RUN_GOVERNOR_NOW")
    if v:
        try:
            return int(float(v))
        except ValueError:
            die(2, "KIT_RUN_GOVERNOR_NOW must be epoch seconds")
    return int(time.time())


def num(x):
    return isinstance(x, (int, float)) and not isinstance(x, bool)


def fmt(x):
    x = round(float(x), 2)
    return str(int(x)) if x == int(x) else str(x)


def allowed_roots():
    roots = {Path.home(), Path(tempfile.gettempdir()), Path("/tmp")}
    return [r.resolve() for r in roots]


def load_contract(path):
    try:
        c = json.load(open(path))
    except Exception as e:
        die(2, "bad contract %s: %s" % (path, e))
    if not isinstance(c, dict):
        die(2, "bad contract: must be a JSON object")
    run = c.get("run")
    if not isinstance(run, str) or not run or not all(ch.isalnum() or ch in "-_." for ch in run) or run.startswith("."):
        die(2, "bad contract: run must be a short name (letters, digits, - _ .)")
    if not isinstance(c.get("progress_cmd"), str) or not c["progress_cmd"].strip():
        die(2, "bad contract: progress_cmd must be a non-empty string")
    exp = c.get("expected_deliverables")
    if not num(exp) or exp <= 0:
        die(2, "bad contract: expected_deliverables must be a positive number")
    b = c.get("budgets")
    if not isinstance(b, dict) or not b or not all(isinstance(k, str) and num(v) and v > 0 for k, v in b.items()):
        die(2, "bad contract: budgets must map provider -> positive number")
    c.setdefault("stall_minutes", 120)
    c.setdefault("pace_margin", 0.25)
    if not num(c["stall_minutes"]) or c["stall_minutes"] <= 0:
        die(2, "bad contract: stall_minutes must be a positive number")
    if not num(c["pace_margin"]) or c["pace_margin"] < 0:
        die(2, "bad contract: pace_margin must be a number >= 0")
    sd = c.get("state_dir") or os.path.join("~/.local/state/kit-run-governor", run)
    if not isinstance(sd, str):
        die(2, "bad contract: state_dir must be a string")
    sdp = Path(os.path.expanduser(sd)).resolve()
    if not any(sdp == r or r in sdp.parents for r in allowed_roots()):
        die(2, "state_dir must be inside your home directory or a temp directory: %s" % sdp)
    c["_state_dir"] = sdp
    return c


def atomic_write(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=".tmp-", dir=str(path.parent))
    try:
        with os.fdopen(fd, "w") as f:
            f.write(text)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def run_cmd(cmd, what):
    try:
        p = subprocess.run(cmd, shell=True, capture_output=True, text=True, timeout=90)
    except Exception as e:
        die(4, "%s failed: %s" % (what, e))
    if p.returncode != 0:
        die(4, "%s failed (exit %d): %s" % (what, p.returncode, p.stderr.strip()[:200]))
    return p.stdout


def read_quota(contract, script_dir):
    """provider -> percent, or None when null/stale/missing."""
    cmd = os.environ.get("KIT_QUOTA_CMD") or (shlex.quote(os.path.join(script_dir, "kit-quota")) + " --json")
    out = run_cmd(cmd, "kit-quota")
    try:
        data = json.loads(out)
    except Exception:
        die(4, "kit-quota did not print JSON")
    if not isinstance(data, dict):
        die(4, "kit-quota JSON is not an object")
    readings, notes = {}, []
    for p in contract["budgets"]:
        wk = (data.get(p) or {}).get("week") if isinstance(data.get(p), dict) else None
        pct = wk.get("percent") if isinstance(wk, dict) else None
        stale = bool(wk.get("stale")) if isinstance(wk, dict) else False
        if not num(pct) or stale:
            readings[p] = None
            notes.append("%s %s" % (p, "stale" if stale else "no reading"))
        else:
            readings[p] = float(pct)
    return readings, notes


def read_progress(contract):
    out = run_cmd(contract["progress_cmd"], "progress_cmd").strip()
    try:
        return int(out.splitlines()[-1].strip()) if out else die(4, "progress_cmd printed nothing")
    except ValueError:
        die(4, "progress_cmd must print one integer, got: %s" % out[:60])


def state_path(c):
    return c["_state_dir"] / "state.json"


def load_state(c):
    try:
        return json.load(open(state_path(c)))
    except FileNotFoundError:
        die(2, "no baseline for run %s: run init first" % c["run"])
    except Exception as e:
        die(2, "state file unreadable: %s" % e)


def save_state(c, st):
    atomic_write(state_path(c), json.dumps(st, indent=1, sort_keys=True) + "\n")


def stop_marker(c):
    return c["_state_dir"] / "stopped"


def line_for(c, st, head):
    spent = ",".join("%s:%s/%s" % (p, fmt(st["spent"].get(p, 0)), fmt(b)) for p, b in c["budgets"].items())
    return "%s run=%s delivered=%d/%s spent=%s" % (head, c["run"], st["delivered"] - st["baseline"]["delivered"], fmt(c["expected_deliverables"]), spent)


def baseline(c, script_dir, t):
    readings, notes = read_quota(c, script_dir)
    delivered = read_progress(c)
    for n in notes:
        print("init: skipping %s" % n, file=sys.stderr)
    return {
        "baseline": {"ts": t, "delivered": delivered, "percent": readings},
        "last_percent": {p: v for p, v in readings.items() if v is not None},
        "spent": {p: 0.0 for p in c["budgets"]},
        "delivered": delivered,
        "progress_ts": t,
        "spent_at_progress": {p: 0.0 for p in c["budgets"]},
        "last_line": "",
    }


def cmd_init(c, script_dir, force):
    if state_path(c).exists() and not force:
        die(2, "baseline already exists for run %s (use --force to replace it)" % c["run"])
    st = baseline(c, script_dir, now())
    try:
        stop_marker(c).unlink()
    except FileNotFoundError:
        pass
    save_state(c, st)
    print("init run=%s delivered=%d baseline=%s" % (c["run"], st["delivered"], ",".join("%s:%s" % (p, fmt(v) if v is not None else "n/a") for p, v in st["baseline"]["percent"].items())))


def notify(c, line, reason):
    f = c.get("ntfy_topic_file")
    if not isinstance(f, str) or not f:
        return
    try:
        topic = Path(os.path.expanduser(f)).read_text().strip()
    except OSError:
        return
    if not topic or not all(ch.isalnum() or ch in "-_" for ch in topic):
        return
    curl = shlex.split(os.environ.get("KIT_RUN_GOVERNOR_CURL") or "curl")
    try:
        subprocess.run(curl + ["-sS", "--max-time", "20", "-d", line, "-H", "Title: %s stopped: %s" % (c["run"], reason), "https://ntfy.sh/" + topic],
                       capture_output=True, timeout=30)
    except Exception:
        pass


def cmd_check(c, script_dir):
    st = load_state(c)
    m = stop_marker(c)
    if m.exists():
        print(m.read_text().strip())
        sys.exit(3)
    t = now()
    readings, notes = read_quota(c, script_dir)
    delivered = read_progress(c)
    for p, v in readings.items():
        if v is None:
            continue
        prev = st["last_percent"].get(p)
        if prev is not None and v > prev:
            st["spent"][p] = st["spent"].get(p, 0.0) + (v - prev)
        st["last_percent"][p] = v  # a drop is a reset: count 0 and continue from the new value
    if delivered > st["delivered"]:
        st["progress_ts"] = t
        st["spent_at_progress"] = dict(st["spent"])
    st["delivered"] = delivered
    got = delivered - st["baseline"]["delivered"]
    frac = got / float(c["expected_deliverables"])
    reason = None
    for p, b in c["budgets"].items():
        if st["spent"].get(p, 0) > b:
            reason = "budget"
            break
    if not reason and t - st["progress_ts"] >= c["stall_minutes"] * 60:
        if any(st["spent"].get(p, 0) > st["spent_at_progress"].get(p, 0) for p in c["budgets"]):
            reason = "stall"
    if not reason:
        for p, b in c["budgets"].items():
            sf = st["spent"].get(p, 0) / float(b)
            if sf >= 0.3 and sf > frac + c["pace_margin"]:
                reason = "pace"
                break
    if reason:
        line = line_for(c, st, "STOP " + reason)
        atomic_write(m, line + "\n")
    else:
        line = line_for(c, st, "OK")
    st["last_line"] = line
    save_state(c, st)
    if reason:
        notify(c, line, reason)
    print(line)
    if notes:
        print("note: ignored " + "; ".join(notes), file=sys.stderr)
    sys.exit(3 if reason else 0)


def cmd_resume(c, script_dir, new_window):
    st = load_state(c)
    m = stop_marker(c)
    had = m.exists()
    try:
        m.unlink()
    except FileNotFoundError:
        pass
    if new_window:
        st = baseline(c, script_dir, now())
        save_state(c, st)
        print("resume run=%s: stop cleared=%s, re-baselined (new budget window)" % (c["run"], "yes" if had else "no"))
        return
    st["progress_ts"] = now()  # restart the stall clock so resume does not re-stop at once
    st["spent_at_progress"] = dict(st["spent"])
    save_state(c, st)
    print("resume run=%s: stop cleared=%s, stall clock restarted, spend and budgets unchanged" % (c["run"], "yes" if had else "no"))


def cmd_status(c):
    st = load_state(c)
    m = stop_marker(c)
    print(st.get("last_line") or "(no check yet)")
    print("state: " + ("STOPPED" if m.exists() else "running"))


def main():
    if len(sys.argv) < 3:
        die(2, USAGE)
    script_dir, sub, args = sys.argv[1], sys.argv[2], sys.argv[3:]
    contract, force, newwin = None, False, False
    i = 0
    while i < len(args):
        a = args[i]
        if a == "--contract" and i + 1 < len(args):
            contract = args[i + 1]; i += 2; continue
        if a == "--force" and sub == "init":
            force = True
        elif a == "--new-budget-window" and sub == "resume":
            newwin = True
        else:
            die(2, USAGE)
        i += 1
    if sub not in ("init", "check", "resume", "status") or not contract:
        die(2, USAGE)
    c = load_contract(contract)
    if sub == "init":
        cmd_init(c, script_dir, force)
    elif sub == "check":
        cmd_check(c, script_dir)
    elif sub == "resume":
        cmd_resume(c, script_dir, newwin)
    else:
        cmd_status(c)


main()
