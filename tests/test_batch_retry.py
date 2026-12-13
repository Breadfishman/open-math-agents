"""Interleaved workers with independent snapshots, a real file remote and a fake clock."""
import contextlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
import batch_retry as retry


class RetryTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        env = patch.dict(os.environ, GIT_ALLOW_PROTOCOL="file", WS=str(self.root), REPO="o/r",
                         GH_TOKEN="", BATCH_RECHECK="", GITHUB_RUN_ID="11")
        env.start()
        self.addCleanup(env.stop)
        subprocess.run(["git", "init", "-q", "--bare", str(self.root / "remote")], check=True)
        retry.git("init", "-q")
        retry.git("remote", "add", "origin", str(self.root / "remote"))
        self.tree = retry.git("mktree", data="")
        self.clock = 100
        self.notices = []
        self.pr = dict(state="open", head={"sha": "a"*40}, base={"ref": "main"}, title="[batch] test")

    def github(self, *args):
        if args[0] == "-X":
            self.notices.append(json.loads(Path(args[-1]).read_text())["body"])
            return {"id": 71}
        return self.pr

    def step(self, worker, action, verdict="fault", confirmed=True, pr="7"):
        bc = self.root / worker
        bc.mkdir(exist_ok=True)
        if action == "begin":
            retry.git("fetch", "-q", "--no-tags", "origin", "+" + retry.REF + "*:" + retry.LOCAL + "*")
        (bc / "v.0.json").write_text(json.dumps(dict(verdict=verdict)))
        (bc / "evidence.0.json").write_text(json.dumps(dict(no_verdict=True, confirmed_oom=confirmed)))
        with patch.object(retry.time, "time", return_value=self.clock), \
                patch.object(retry, "github", self.github), contextlib.redirect_stdout(None):
            try:
                retry.main(bc, pr, "a"*40, "proofs/a.lean", "b"*40, action, __file__, self.tree, "")
            except SystemExit as exc:
                return exc.code
        return 0

    def test_overlap_and_unrelated_writer(self):
        for w in "abc":
            self.step(w, "begin", pr="8" if w == "c" else "7")
        self.step("a", "reserve")
        with self.assertRaises(RuntimeError):
            self.step("b", "reserve")
        self.step("c", "reserve", pr="8")
        self.assertEqual(self.step("d", "begin"), 11)
        self.assertEqual(self.step("a", "finish"), 11)
        self.assertEqual(self.step("e", "begin", pr="8"), 11)
        self.assertEqual(len(self.notices), 1)

    def test_interrupted_retry_and_late_verdict(self):
        self.step("a", "begin")
        self.step("a", "reserve")
        self.clock += retry.LEASE + 1
        self.assertEqual(self.step("b", "begin"), 11)
        self.assertIn("interrupted", self.notices[0])
        self.assertEqual(self.step("a", "finish", "accepted"), 0)
        self.assertEqual(self.step("c", "begin"), 0)

    def test_stale_reservation_after_recovery(self):
        self.step("a", "begin")
        self.step("b", "begin")
        self.step("a", "reserve")
        self.step("a", "finish", "accepted")
        with self.assertRaises(RuntimeError):
            self.step("b", "reserve")

    def test_expired_unknown_is_not_permanent(self):
        self.step("a", "begin")
        self.step("a", "reserve", confirmed=False)
        self.clock += retry.COOLDOWN + 1
        self.assertEqual(self.step("b", "begin"), 0)

    def test_changed_head_never_gets_old_notice(self):
        self.step("a", "begin")
        self.step("a", "reserve")
        self.pr["head"]["sha"] = "c"*40
        self.assertNotEqual(self.step("a", "finish"), 0)
        self.assertEqual(self.notices, [])

    def test_one_dispatch_cannot_unlock_itself(self):
        with patch.dict(os.environ, BATCH_RECHECK="7"):
            self.step("a", "begin")
            self.step("a", "reserve")
            self.step("a", "finish")
            self.assertEqual(self.step("b", "begin"), 11)
            with patch.dict(os.environ, GITHUB_RUN_ID="12"):
                self.assertEqual(self.step("c", "begin"), 0)

    def test_lost_clear_then_another_shard_writes(self):
        self.step("a", "begin")
        self.step("a", "reserve")
        git = retry.git

        def lost(*args, **kw):
            result = git(*args, **kw)
            if args[0] == "push":
                with patch.object(retry, "git", git):
                    self.step("b", "begin", pr="8")
                    self.step("b", "reserve", pr="8")
                raise RuntimeError("lost clear")
            return result

        with patch.object(retry, "git", lost):
            self.assertEqual(self.step("a", "finish", "accepted"), 0)

    def test_unacknowledged_notice_only_reconciles(self):
        self.step("a", "begin")
        self.step("a", "reserve")
        send = self.github

        def lost(*args):
            if args[0] == "--paginate":
                return []
            result = send(*args)
            return None if args[0] == "-X" else result

        self.github = lost
        self.assertIn("uncertain", str(self.step("a", "finish")))
        self.assertIn("uncertain", str(self.step("b", "begin")))
        self.assertEqual(len(self.notices), 1)

    def test_partial_clone_keeps_other_records_lazy(self):
        self.step("a", "begin")
        self.step("a", "reserve")
        other = json.loads((self.root / "a/retry.json").read_bytes())["version"]
        remote = self.root / "remote"
        retry.git("-C", str(remote), "config", "uploadpack.allowFilter", "true")
        clone = self.root / "cold"
        retry.git("clone", "-q", "--no-checkout", "--filter=blob:none", remote.as_uri(), str(clone))
        with patch.dict(os.environ, WS=str(clone)):
            self.step("b", "begin", pr="8")
            self.step("b", "reserve", pr="8")
            self.assertIn("?" + other, retry.git("rev-list", "--objects", "--missing=print", "--all"))
            self.assertEqual(self.step("c", "begin"), 11)

    def test_expired_result_cannot_replace_a_new_dispatch(self):
        self.step("a", "begin")
        self.step("a", "reserve")
        self.clock += retry.LEASE + 1
        self.step("b", "begin")
        with patch.dict(os.environ, BATCH_RECHECK="7"):
            self.step("c", "begin")
            self.step("c", "reserve")
        with self.assertRaises(RuntimeError):
            self.step("a", "finish", "rejected")
        self.assertEqual(self.step("c", "finish", "accepted"), 0)

    def test_unknown_cooldown_does_not_repeat_notification(self):
        for worker in ("a", "b"):
            self.assertEqual(self.step(worker, "begin"), 0)
            self.step(worker, "reserve", confirmed=False)
            self.step(worker, "finish", confirmed=False)
            self.clock += retry.COOLDOWN + 1
        self.assertEqual(len(self.notices), 1)

    def test_solo_preparation_failure_leaves_retry_due(self):
        self.step("a", "begin")
        self.step("a", "reserve")
        self.step("a", "finish", "defer", confirmed=False)
        self.assertEqual(self.step("b", "begin"), 0)
        self.assertIn("solo retry due", (self.root / "b/v.0.json").read_text())
        self.step("b", "reserve")
        self.assertEqual(self.step("b", "finish", "accepted"), 0)
        self.assertEqual(self.notices, [])


if __name__ == "__main__":
    unittest.main()
