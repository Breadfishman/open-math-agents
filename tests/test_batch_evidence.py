"""Fictional host records and checker output only. No live cgroups or Lean."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
import batch_evidence as evidence


class EvidenceTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.work = self.root / "work"
        self.work.mkdir()
        self.output = self.root / "evidence.json"
        self.checker = self.root / "check.sh"
        self.checker.write_text('touch "$2/tail"\necho progress\necho "$FIXTURE"\n')
        self.task = self.root / "2"
        self.task.mkdir()
        children = self.root / "1/task/1"
        children.mkdir(parents=True)
        (children / "children").write_text("2")
        (self.root / "1/cgroup").write_text("0::/runner")
        (self.task / "cmdline").write_bytes(b"\0".join(
            os.fsencode(s) for s in ("/usr/bin/timeout", "-k", "30", "3400", "bwrap",
                                     "--bind", self.work / "out", "/work/out")))
        (self.task / "cgroup").write_text("0::/system.slice/run-example.scope")
        self.scope = self.root / "system.slice/run-example.scope"
        self.scope.mkdir(parents=True)
        (self.scope / "memory.max").write_text("123")
        self.events = self.scope / "memory.events.local"
        self.events.write_text("max 7\noom 0\noom_kill 0\n")
        self.result = {"verdict": "fault", "reason": "checker produced no verdict: out of memory (over 13G)",
                       "confirmed_oom": True}

    def run_fixture(self, verdict="fault", reason=None, on_poll=None):
        output = dict(self.result, verdict=verdict)
        if reason is not None:
            output["reason"] = reason
        cmd = ["bash", str(self.checker), "commit", str(self.work), "7", "c" * 40]
        observe = evidence.observe

        def fake_host(check, work):
            # Simulate the checker exiting as we receive the first event.
            with patch.object(evidence.select, "poll") as poll:
                poll.return_value.poll.side_effect = on_poll or self.kill_event
                return observe(1, work, lambda: False, self.root, self.root)

        with patch.dict(os.environ, FIXTURE=json.dumps(output), BATCH_ATTEMPT="test-42"), \
                patch.object(evidence, "monitor", fake_host):
            result = evidence.run(self.output, "a" * 40, "proofs/a.lean", "b" * 40,
                                  "d" * 40, "alone", cmd)
        meta = json.loads(self.output.read_text())
        self.assertEqual((meta["attempt"], meta["pr"], meta["mode"]), ("test-42", 7, "alone"))
        self.assertEqual((meta["head"], meta["commit"]), ("a" * 40, "c" * 40))
        return result, meta

    def kill_event(self, _):
        self.events.write_text("max 8\noom 1\noom_kill 1\n")
        return True

    def test_check_one_end_to_end_and_stale_record(self):
        repo = Path(__file__).resolve().parents[1]
        handler = (repo / "tools/batch_pr.sh").read_text()
        handler = handler[handler.index("check_one() {"):handler.index("# What a file")]
        self.checker.write_text('mkdir -p "$2"; touch "$2/tail"; echo "$FIXTURE"\n')
        script = handler + """
set -eu
PR=7 WS=$BC NOLOCAL=0 DRY_RUN=0 CREDIT_ONLY=0 guarded=1
PATHS=(proofs/a.lean); BLOB=(abc); HEAD_SHA=def
G=(fake_git)
fake_git() { echo synthetic_commit; }
log() { echo "$*"; }
with_files() { echo tree; }
export BATCH_ATTEMPT=designated
check_one 0 phase_tip
cat "$BC/v.0.json"
with_files() { return 1; }
check_one 0 phase_tip
[[ ! -e $BC/evidence.0.json ]]
"""
        run = subprocess.run(["bash", "-c", script], check=True, capture_output=True, text=True,
                             env=dict(os.environ, ROOT=str(repo), BC=str(self.root),
                                      CHECK=str(self.checker), FIXTURE=json.dumps(self.result)))
        meta, result = run.stdout.splitlines()
        self.assertIn('"attempt":"designated"', meta)
        self.assertIn('"confirmed_oom":false', meta)
        self.assertIn("unconfirmed", json.loads(result)["reason"])

    def test_confirmed(self):
        result, meta = self.run_fixture()
        self.assertTrue(meta["confirmed_oom"])
        self.assertEqual(result["verdict"], "fault")
        self.assertIn("run-example.scope", str(meta["observation"]))

    def test_valid_verdict_wins(self):
        for verdict in ("accepted", "rejected"):
            result, meta = self.run_fixture(verdict, "fixture")
            self.assertEqual(result["verdict"], verdict)
            self.assertEqual(meta["disposition"], verdict)
            self.assertFalse(meta["confirmed_oom"])

    def test_missed_or_stale_scope_and_ambiguous_exit(self):
        (self.task / "cgroup").write_text("0::/runner")
        result, meta = self.run_fixture()
        self.assertFalse(meta["confirmed_oom"])
        self.assertIn("unconfirmed", result["reason"])
        (self.task / "cgroup").write_text("0::/system.slice/run-example.scope")
        self.events.write_text("max 7\noom 1\noom_kill 1\n")
        reason = "checker produced no verdict (exit 124)"
        result, meta = self.run_fixture(reason=reason)
        self.assertEqual((result["reason"], meta["disposition"]), (reason, "unknown"))

    def test_teardown_and_missing_counters(self):
        def vanished(_):
            raise OSError("scope disappeared")
        self.assertFalse(self.run_fixture(on_poll=vanished)[1]["confirmed_oom"])
        self.events.write_text("max 10\n")
        self.assertFalse(self.run_fixture()[1]["confirmed_oom"])

    def test_wrong_workdir_and_uncapped_child(self):
        (self.scope / "memory.max").write_text("max")
        self.assertFalse(self.run_fixture()[1]["confirmed_oom"])
        (self.scope / "memory.max").write_text("123")
        (self.task / "cmdline").write_bytes(b"timeout\0bwrap\0--bind\0other\0/work/out")
        self.assertFalse(self.run_fixture()[1]["confirmed_oom"])

    def test_broken_output_is_unknown_even_with_an_observation(self):
        self.checker.write_text('echo truncated')
        result, meta = self.run_fixture()
        self.assertEqual(result["verdict"], "fault")
        self.assertTrue(meta["no_verdict"])
        self.assertFalse(meta["confirmed_oom"])


if __name__ == "__main__":
    unittest.main()
