"""Read-only host evidence for batch_pr.sh. A missed observation is unknown."""
import hashlib
import json
import os
from pathlib import Path
import re
import select
import subprocess
import sys
import tempfile
import time
import uuid


def scope_for(pid, parent, work, proc, groups):
    """Match this invocation's host timeout, including its private output mount."""
    for child in (proc / str(pid) / "task" / str(pid) / "children").read_text().split():
        task = proc / child
        try:
            argv = (task / "cmdline").read_bytes().split(b"\0")
            if os.path.basename(argv[0]) == b"timeout" and b"bwrap" in argv:
                if [b"--bind", os.fsencode(work / "out"), b"/work/out"] not in (
                        argv[i:i+3] for i, arg in enumerate(argv) if arg == b"--bind"):
                    continue
                group = (task / "cgroup").read_text().strip()
                if group == parent or not re.fullmatch(r"0::/(?:[\w.-]+\.slice/)+run-[\w-]+\.scope", group):
                    continue
                scope = groups / group[4:]
                if (scope / "memory.max").read_text().strip().isdigit():
                    return scope
            elif (task / "comm").read_text().strip() in {"bash", "sudo", "systemd-run", "sh"}:
                found = scope_for(child, parent, work, proc, groups)
                if found:
                    return found
        except OSError:
            continue  # transient child, never search inside bwrap
    return None


def counters(events):
    events.seek(0)
    fields = dict(line.split() for line in events)
    return {k: int(fields[k]) for k in ("max", "oom", "oom_kill")}


def observe(pid, work, alive, proc, groups):
    parent = (proc / str(pid) / "cgroup").read_text().strip()
    while True:
        scope = scope_for(pid, parent, work, proc, groups)
        if scope:
            break
        if not alive():
            return "scope not observed"
        time.sleep(.1)
    with (scope / "memory.events.local").open() as events:
        poll = select.poll()
        poll.register(events, select.POLLPRI)
        before = counters(events)
        if before["oom"] or before["oom_kill"]:
            return "missed clean baseline"
        while True:
            # Read on notification AND on exit. A missed poll is not proof
            # that nothing happened. A vanished counter remains unknown.
            poll.poll(250)
            after = counters(events)
            if all(after[k] > before[k] for k in before):
                return {"scope": scope.name, "before": before, "after": after}
            if not alive():
                return "no confirmed scope kill"


def monitor(check, work):
    return observe(check.pid, work, lambda: check.poll() is None, Path("/proc"), Path("/sys/fs/cgroup"))


def run(output, head, path, blob, tip, mode, cmd):
    # The observer is outside the checker. Neither verdict fields, tail text
    # nor a signal establish that the check hit its memory limit.
    work, pr, commit = cmd[3:]
    work = Path(work)
    attempt = os.getenv("BATCH_ATTEMPT") or uuid.uuid4().hex
    context = {k: os.getenv(k) for k in ("GITHUB_RUN_ID", "GITHUB_RUN_ATTEMPT", "SHARD", "CHECK_MEM")}
    context["checker_sha256"] = hashlib.sha256(Path(cmd[1]).read_bytes()).hexdigest()
    with tempfile.TemporaryFile() as stdout, subprocess.Popen(cmd, stdout=stdout) as check:
        try:
            observation = monitor(check, work)
        except (OSError, KeyError, ValueError) as exc:
            observation = "observer unavailable: " + type(exc).__name__
        check.wait()
        stdout.seek(0)
        line = b""
        for line in stdout:
            pass  # commit mode emits a single verdict on its last line
    try:
        result = json.loads(line)
        if not isinstance(result, dict) or result.get("verdict") not in ("accepted", "rejected", "fault", "defer"):
            raise ValueError()
    except ValueError:
        result = {"verdict": "fault", "reason": "the checker printed no readable verdict"}
    verdict = result["verdict"]
    missing = verdict == "fault"
    sandbox_exit = missing and (work / "tail").is_file()
    confirmed = sandbox_exit and isinstance(observation, dict)
    if confirmed:
        result["reason"] = "checker produced no verdict: confirmed memory limit event"
    elif verdict == "fault" and str(result.get("reason")).startswith("checker produced no verdict: out of memory"):
        result["reason"] = "checker produced no verdict (memory limit unconfirmed)"
    disposition = verdict if verdict in ("accepted", "rejected") else "confirmed_oom" if confirmed else "unknown"
    evidence = dict(attempt=attempt, pr=int(pr), head=head, path=path, blob=blob, commit=commit,
                    tip=tip, mode=mode, context=context, observation=observation,
                    confirmed_oom=confirmed, no_verdict=missing, sandbox_exit=sandbox_exit, disposition=disposition)
    tmp = output.with_suffix(".tmp")
    try:
        tmp.write_text(json.dumps(evidence, separators=(",", ":")))
        tmp.replace(output)
    except OSError:
        # check_one logs a missing record. Do not lose an actual verdict.
        pass
    return result


if __name__ == "__main__":
    print(json.dumps(run(Path(sys.argv[1]), *sys.argv[2:7], sys.argv[7:])))
