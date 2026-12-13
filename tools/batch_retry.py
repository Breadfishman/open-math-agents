"""One solo retry for a single-file [batch]. Only faulty checks need shared writes."""
import base64
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import time
import uuid

sys.path.insert(0, str(Path(__file__).resolve().parent))
from proof_checkout import lint_prerequisites

REF = "refs/heads/batch-retry-state"
LOCAL = "refs/batch/retry-state"
LEASE = 5 * 3600  # longer than the entire 280-minute work step
COOLDOWN = 6 * 3600


def git(*args, data=None):
    cmd = ["git", "-C", os.environ["WS"]]
    if args[0] == "push" and os.getenv("GH_TOKEN"):
        auth = base64.b64encode(("x-access-token:" + os.environ["GH_TOKEN"]).encode()).decode()
        cmd += ["-c", "http.https://github.com/.extraheader=AUTHORIZATION: basic " + auth]
    try:
        p = subprocess.run(cmd + list(args), input=data, text=True, stdout=subprocess.PIPE, timeout=60)
    except subprocess.TimeoutExpired:
        raise RuntimeError(f"retry state {args[0]} timed out") from None
    if p.returncode:
        raise RuntimeError(f"retry state {args[0]} failed")
    return p.stdout.strip()


class Record:
    """One branch. Each file is a separate retry decision. Never check out the state tree."""
    def __init__(self, key=None, *, snapshot=None):
        if snapshot:
            self.__dict__.update(json.loads(snapshot.read_bytes()))
            return
        self.key = key
        self.tip = git("for-each-ref", "--format=%(objectname)", LOCAL)
        self.version = self.lookup()
        self.data = json.loads(git("cat-file", "blob", self.version)) if self.version else {}

    def lookup(self):
        line = self.tip and git("ls-tree", self.tip, "--", self.key)
        return line.split()[2] if line else ""

    def save(self, late=None):
        # Unique even for two workers on the same second. Retry a competing
        # shard's push only if our own entry hasn't changed.
        new = ""
        if self.data:
            self.data["event"] = uuid.uuid4().hex
            new = git("hash-object", "-w", "--stdin", data=json.dumps(self.data))
        for attempt in range(3):
            entries = git("ls-tree", self.tip).splitlines() if self.tip else []
            lines = [e for e in entries if not e.endswith("\t" + self.key)]
            if new:
                lines.append(f"100644 blob {new}\t{self.key}")
            tree = git("mktree", "--missing", data="\n".join(lines) + ("\n" if lines else ""))
            parent = ["-p", self.tip] if self.tip else []
            commit = git("-c", "user.name=batch", "-c", "user.email=batch@localhost",
                         "commit-tree", tree, *parent, "-m", f"batch retry {self.key} {uuid.uuid4().hex}")
            try:
                git("push", "-q", "--force-with-lease=" + REF + ":" + self.tip, "origin", commit + ":" + REF)
                self.tip, self.version = commit, new
                return
            except RuntimeError:
                git("fetch", "-q", "--no-tags", "origin", "+" + REF + ":" + LOCAL)
                previous = self.tip
                self.tip = git("rev-parse", LOCAL)
                current = self.lookup()
                if self.tip == commit or (new and current == new):
                    self.version = new  # push succeeded, reply lost
                    return
                if not current and not new and not git("rev-list", "-1", commit, "--not", self.tip):
                    # Our clear landed before an unrelated writer's update.
                    if not git("rev-list", "-1", commit + ".." + self.tip, "--", self.key):
                        self.version = ""
                        return
                if not current and not self.version:
                    # An initially absent key can have been reserved AND cleared.
                    revisions = previous + ".." + self.tip if previous else self.tip
                    if git("rev-list", "-1", revisions, "--", self.key):
                        raise RuntimeError("retry already completed")
                if late and current:
                    # A lost worker can still return a verdict for precisely
                    # the interrupted reservation, never a later recheck.
                    other = json.loads(git("cat-file", "blob", current))
                    if other.get("phase") == "interrupted" and other["reservation"] == late:
                        self.version = current
                if current != self.version or attempt == 2:
                    raise RuntimeError("superseded or unavailable retry state")


def github(*args):
    try:
        return json.loads(subprocess.check_output(["gh", "api", *args], timeout=60))
    except (subprocess.SubprocessError, OSError, ValueError):
        return None


def notify(row, bc, endpoint):
    d = row.data
    phase = d["phase"]
    message = {
        "held": "No verdict after a memory limit event and a retry. Automatic checks paused.",
        "cooldown": "No verdict after retry. The cause is unclear. Automatic checks will wait at least six hours.",
        "interrupted": "Retry interrupted. No verdict recorded. Automatic checks paused.",
    }[phase]
    print(f"#{d['pr']} {d['head']} {message}", file=sys.stderr)
    if d.get("notice") == "sent":
        return
    pr = github(endpoint + "/pulls/" + d["pr"])
    if not (pr and pr.get("state") == "open" and pr["head"]["sha"] == d["head"]
            and pr["base"]["ref"] == "main" and pr["title"].lstrip().lower().startswith("[batch]")):
        sys.exit("cannot confirm current batch head for notice")
    fresh = not d.get("notice")
    if fresh:
        d["notice"] = uuid.uuid4().hex
        row.save()  # a restart must only reconcile this POST
    body = (f"**Batch #{d['pr']}** `{d['path']}` at `{d['head']}`\n\n{message} "
            "The PR remains open. Push a new revision or ask a maintainer to recheck.\n"
            f"<!-- batch-hold {d['notice']} -->")
    comments = endpoint + "/issues/" + d["pr"] + "/comments"
    receipt = None
    if fresh:
        payload = bc / "comment.json"
        payload.write_text(json.dumps({"body": body}))
        receipt = (github("-X", "POST", comments, "--input", str(payload)) or {}).get("id")
    if not receipt:
        pages = github("--paginate", "--slurp", comments + "?per_page=100") or []
        receipt = next((c["id"] for page in pages for c in page
                        if c["user"]["login"] == "github-actions[bot]" and
                        c["body"].replace("\r\n", "\n") == body), None)
    if not receipt:
        sys.exit(f"::warning::#{d['pr']} uncertain hold notice {d['notice']}. "
                 "Check the run and bot comments. If missing, post the status manually.")
    print(f"#{d['pr']} hold comment {receipt}", file=sys.stderr)
    d.update(notice="sent", comment=receipt)
    row.save()


def main(bc, pr, head, path, blob, action, *args):
    bc = Path(bc)
    snapshot = bc / "retry.json"
    now = int(time.time())
    if action == "begin":
        # Relevant checker inputs, not the constantly changing main SHA.
        checker, tip, caps = args
        inputs = git("ls-tree", tip, "--", path, *lint_prerequisites(path),
                     "tools/check.sh", "tools/lint.py", "tools/prooflen.py", "tools/oma_stage.lean",
                     "tools/oma_guard.lean", "tools/oma_audit.lean", "tools/proof_checkout.py")
        scope = json.dumps([path, blob, inputs, caps]).encode()
        context = hashlib.sha256(Path(checker).read_bytes() + scope).hexdigest()
        row = Record(f"{pr}-{head}-{context}")
        d = row.data
        dispatch = os.getenv("GITHUB_RUN_ID") if os.getenv("BATCH_RECHECK") == pr else None
        phase = d.get("phase")
        if phase in ("running", "reserved") and now < d["until"]:
            print(f"#{pr}: another worker owns this check until {d['until']}", file=sys.stderr)
            sys.exit(11)
        if dispatch and not d:
            d["dispatch"] = dispatch  # persist only on fault
        elif dispatch and phase != "due" and dispatch != d.get("dispatch"):
            d.clear()
            d.update(dispatch=dispatch, phase="running", until=now + LEASE)
            row.save()
        elif phase == "reserved" and d["first"].get("confirmed_oom"):
            d.update(phase="interrupted", notice=None)
            row.save()
        elif phase in ("running", "reserved", "cooldown") and now >= d["until"]:
            d.update(phase="running", until=now + LEASE)
            row.save()
        elif phase == "due":
            if dispatch:
                d["dispatch"] = dispatch
            (bc / "v.0.json").write_text('{"verdict":"fault","reason":"solo retry due"}')
        if d.get("phase") in ("held", "cooldown", "interrupted"):
            notify(row, bc, "repos/" + os.environ["REPO"])
            sys.exit(11)
        print("due" if d.get("phase") == "due" else "initial")
    else:
        row = Record(snapshot=snapshot)
        d = row.data
        result = json.loads((bc / "v.0.json").read_bytes())
        evidence = bc / "evidence.0.json"
        obs = json.loads(evidence.read_bytes()) if evidence.exists() else {}
        if action in ("reserve", "defer"):
            if action == "defer" and result["verdict"] != "fault":
                return
            if action == "defer" and d.get("phase") == "due":
                sys.exit(11)
            if d.get("phase") != "due":
                d.update(pr=pr, head=head, path=path, blob=blob, first=obs)
            d.update(phase="reserved" if action == "reserve" else "due", until=now + LEASE,
                     reservation=uuid.uuid4().hex)
            row.save()
            if action == "defer":
                sys.exit(11)
        elif result["verdict"] in ("accepted", "rejected"):
            if row.version:
                late = d.get("reservation") if d["phase"] == "reserved" else None
                d.clear()
                row.save(late=late)
            return
        elif d.get("phase") == "reserved" and result["verdict"] == "defer":
            # Couldn't prepare the solo check. It still has its turn.
            d.update(phase="due", last=obs)
            row.save()
            sys.exit(11)
        elif d.get("phase") == "reserved" or result["verdict"] == "fault":
            confirmed = obs.get("confirmed_oom") or (
                obs.get("sandbox_exit") and d.get("first", {}).get("confirmed_oom"))
            if confirmed:
                d.pop("notice", None)
            d.update(pr=pr, head=head, path=path, blob=blob, last=obs,
                     phase="held" if confirmed else "cooldown", until=now + COOLDOWN)
            row.save()
            notify(row, bc, "repos/" + os.environ["REPO"])
            sys.exit(11)
        elif d.get("phase") == "running":
            d.clear()
            row.save()
    snapshot.write_text(json.dumps(vars(row)))


if __name__ == "__main__":
    main(*sys.argv[1:])
