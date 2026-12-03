#!/usr/bin/env python3
"""PTY driver for `pr-agent init` — spawns the command on a real pty and
exercises the interactive prompt: candidate selection, mixed input, typo
re-prompting, and the abort paths (blank, q, Ctrl-C, EOF) with their
zero-write/temp-leak guarantees. Usage: init_pty.py REPO_ROOT STUB_BIN SCRATCH_REPO

Prints one `ok`/`FAIL` line per assertion; exit status 1 on any failure."""
import os
import pty
import select
import shlex
import shutil
import struct
import subprocess
import sys
import tempfile
import termios
import fcntl
import time

ROOT, STUBBIN, SCRATCH = sys.argv[1:4]
TOOL = os.path.join(ROOT, "pr-agent")
OKC = 0
FAILC = 0


def ok(name):
    global OKC
    OKC += 1
    print("ok   %s" % name, flush=True)


def bad(name, why):
    global FAILC
    FAILC += 1
    print("FAIL %s — %s" % (name, why), flush=True)


class Pty:
    def __init__(self, rows=24, cols=80):
        self.master, self.slave = pty.openpty()
        fcntl.ioctl(self.slave, termios.TIOCSWINSZ,
                    struct.pack("HHHH", rows, cols, 0, 0))
        self.buf = b""

    def spawn(self, cmd, env):
        slave = self.slave
        pid = os.fork()
        if pid == 0:
            os.setsid()
            fcntl.ioctl(slave, termios.TIOCSCTTY, 0)
            os.dup2(slave, 0)
            os.dup2(slave, 1)
            os.dup2(slave, 2)
            os.execvpe("/bin/bash", ["bash", "-c", cmd], env)
        return pid

    def pump_until(self, pat, secs):
        end = time.time() + secs
        while time.time() < end:
            if pat in self.buf:
                return True
            r, _, _ = select.select([self.master], [], [], 0.1)
            if r:
                try:
                    self.buf += os.read(self.master, 65536)
                except OSError:
                    break
        return pat in self.buf

    def pump(self, secs):
        end = time.time() + secs
        while time.time() < end:
            r, _, _ = select.select([self.master], [], [], 0.1)
            if r:
                try:
                    self.buf += os.read(self.master, 65536)
                except OSError:
                    break

    def close(self):
        for fd in (self.master, self.slave):
            try:
                os.close(fd)
            except OSError:
                pass


def reaped(p, pid, secs):
    # the master must be drained while waiting: on macOS a pty session leader
    # cannot complete exit while its output sits unread in the tty queue —
    # the child sticks in a kernel exit state otherwise
    end = time.time() + secs
    while time.time() < end:
        r, _, _ = select.select([p.master], [], [], 0.1)
        if r:
            try:
                p.buf += os.read(p.master, 65536)
            except OSError:
                pass
        w, status = os.waitpid(pid, os.WNOHANG)
        if w == pid:
            if os.WIFEXITED(status):
                return os.WEXITSTATUS(status)
            return 128 + os.WTERMSIG(status)
    return None


def cfg_bots(state):
    cfg = os.path.join(state, "repos", "test__ptyrepo", "config")
    if not os.path.exists(cfg):
        return None
    out = subprocess.run(
        ["/bin/bash", "-c", '. "%s" 2>/dev/null; printf "%%s" "$CFG_BOTS"' % cfg],
        capture_output=True, text=True)
    return out.stdout


def scenario(name, send, expect, subcmd="init"):
    """One pty run: fresh state/TMPDIR/HOME, wait for the prompt, assert the
    candidates file is staged in TMPDIR, write send, assert rc/config/leaks.
    subcmd is the pr-agent verb."""
    state = tempfile.mkdtemp(prefix="initpty-state.")
    tmpd = tempfile.mkdtemp(prefix="initpty-tmp.")
    home = tempfile.mkdtemp(prefix="initpty-home.")
    ghlog = os.path.join(state, "gh.log")
    try:
        env = dict(os.environ)
        env.update({
            "PR_AGENT_STATE_DIR": state,
            "HOME": home,
            "TMPDIR": tmpd,
            "PR_AGENT_UPDATE_CHECK": "0",
            "PATH": STUBBIN + ":" + env.get("PATH", ""),
            "GH_STUB_LOG": ghlog,
        })
        env.pop("PR_AGENT_REPO", None)
        p = Pty()
        pid = p.spawn("cd %s && exec %s %s" % (shlex.quote(SCRATCH), shlex.quote(TOOL), subcmd), env)
        if not p.pump_until(b"reviewer bots> ", 10):
            bad(name + ": prompt appears", "no prompt within 10s — got: %r" % p.buf[-300:])
            try:
                os.kill(pid, 9)
            except OSError:
                pass
            os.waitpid(pid, 0)
            p.close()
            return
        staged = [f for f in os.listdir(tmpd) if f.startswith("pr-agent-init-cands.")]
        if len(staged) == 1:
            ok(name + ": candidates staged in TMPDIR")
        else:
            bad(name + ": candidates staged in TMPDIR", "want one pr-agent-init-cands.* file, got %r" % staged)
        if send:
            os.write(p.master, send)
        rc = reaped(p, pid, 10)
        p.pump(0.3)
        p.close()
        if rc is None:
            bad(name + ": process exits", "still running after input")
            try:
                os.kill(pid, 9)
                os.waitpid(pid, 0)
            except OSError:
                pass
            return
        want_rc = expect["rc"]
        if rc == want_rc:
            ok(name + ": rc %d" % want_rc)
        else:
            bad(name + ": rc", "want %d got %d" % (want_rc, rc))
        if "cfg" in expect:
            got = cfg_bots(state)
            if got == expect["cfg"]:
                ok(name + ": saved value")
            else:
                bad(name + ": saved value", "want %r got %r" % (expect["cfg"], got))
        else:
            if cfg_bots(state) is None:
                ok(name + ": nothing saved")
            else:
                bad(name + ": nothing saved", "config exists: %r" % cfg_bots(state))
        for pat in expect.get("out", []):
            if pat.encode() in p.buf:
                ok(name + ": shows " + pat[:40])
            else:
                bad(name + ": output", "missing %r in %r" % (pat, p.buf[-400:]))
        leaks = [f for f in os.listdir(tmpd) if not f.startswith(".")]
        if not leaks:
            ok(name + ": no temp leaks")
        else:
            bad(name + ": temp leaks", leaks)
        for f in expect.get("files", []):
            path = os.path.join(state, "repos", "test__ptyrepo", f)
            if os.path.exists(path):
                ok(name + ": " + f + " written")
            else:
                bad(name + ": state files", f + " missing")
        for f in expect.get("nofiles", []):
            path = os.path.join(state, "repos", "test__ptyrepo", f)
            if not os.path.exists(path):
                ok(name + ": no " + f)
            else:
                bad(name + ": state files", f + " present: %r" % open(path).read()[:80])
        if "ghlog" in expect:
            try:
                log = open(ghlog).read()
            except OSError:
                log = ""
            for pat in expect["ghlog"]:
                if pat in log:
                    ok(name + ": gh called " + pat)
                else:
                    bad(name + ": gh log", "missing %r in %r" % (pat, log))
            for pat in expect.get("noghlog", []):
                if pat not in log:
                    ok(name + ": gh not called " + pat)
                else:
                    bad(name + ": gh log", "unexpected %r in %r" % (pat, log))
    finally:
        shutil.rmtree(state, ignore_errors=True)
        shutil.rmtree(tmpd, ignore_errors=True)
        shutil.rmtree(home, ignore_errors=True)


print("init-pty: interactive prompt on a real pty", flush=True)

scenario("candidate selection", b"1\n", {
    "rc": 0, "cfg": "averrooes[bot]",
    "out": ["Reviewer bots seen in recent reviews", "averrooes[bot]", "other-review[bot]"],
    "ghlog": ["graphql"],
    # the picked login was observed in reviews — no existence lookup for it
    "noghlog": ["users/averrooes"],
})

scenario("mixed numeric and manual", b"1,manual[bot]\n", {
    "rc": 0, "cfg": "averrooes[bot],manual[bot]",
    # manual entries do get the existence check
    "ghlog": ["users/manual[bot]"],
})

scenario("manual entry only", b"typed[bot]\n", {
    "rc": 0, "cfg": "typed[bot]",
})

scenario("typo re-prompts then succeeds", b"not a login!!\n2\n", {
    "rc": 0, "cfg": "other-review[bot]",
    "out": ["invalid login", "try again"],
})

scenario("none disables", b"none\n", {
    "rc": 0, "cfg": "none",
})

scenario("blank aborts", b"\n", {
    "rc": 1, "out": ["aborted"],
})

scenario("q aborts", b"q\n", {
    "rc": 1, "out": ["aborted"],
})

scenario("whitespace-padded q aborts", b"  q  \n", {
    "rc": 1, "out": ["aborted"],
})

scenario("ctrl-c aborts", b"\x03", {
    "rc": 130,
})

scenario("eof aborts", b"\x04", {
    "rc": 1,
})

print("init-pty: on integration", flush=True)

scenario("on: selection then launch", b"1\n", {
    "rc": 0, "cfg": "averrooes[bot]",
    "files": ["targets", "pid"],
    "out": ["watching"],
}, subcmd="on")

scenario("on: abort stops the launch", b"q\n", {
    "rc": 1,
    "nofiles": ["targets", "pid"],
    "out": ["not starting the watcher"],
}, subcmd="on")

print()
print("init-pty: %d passed, %d failed" % (OKC, FAILC), flush=True)
sys.exit(1 if FAILC else 0)
