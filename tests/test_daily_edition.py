import io
import json
import os
import socket
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "skills" / "install-githubsync" / "scripts"))

import daily_edition  # noqa: E402

GOOD = {"kind": "content", "title": "Letter", "body_file": "letter.html", "email_message_id": "<a@example.com>"}


def git(cwd: Path, *args: str) -> str:
    return subprocess.run(["git", "-C", str(cwd), *args], check=True, capture_output=True, text=True).stdout


class DailyEditionTests(unittest.TestCase):
    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        env = {
            "GIT_AUTHOR_NAME": "Test", "GIT_AUTHOR_EMAIL": "test@example.com",
            "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "test@example.com",
            "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1",
        }
        patcher = mock.patch.dict(os.environ, env)
        patcher.start()
        self.addCleanup(patcher.stop)

        self.remote = self.root / "remote.git"
        subprocess.run(["git", "init", "-q", "--bare", "-b", "main", str(self.remote)], check=True)
        self.repo = self.root / "library"
        subprocess.run(["git", "clone", "-q", str(self.remote), str(self.repo)], check=True, capture_output=True)
        git(self.repo, "checkout", "-q", "-b", "main")
        (self.repo / "README.md").write_text("library\n", encoding="utf-8")
        git(self.repo, "add", "README.md")
        git(self.repo, "commit", "-q", "-m", "start")
        git(self.repo, "push", "-q", "-u", "origin", "main")

        self.inbox = self.root / "inbox"
        self.inbox.mkdir()
        (self.inbox / "letter.html").write_text("<p>Dear reader.</p>", encoding="utf-8")

    def _manifest(self, *items: dict) -> None:
        (self.inbox / "manifest.json").write_text(json.dumps({"items": list(items)}), encoding="utf-8")

    def _run(self, inbox: Path | None = None) -> tuple[int, dict]:
        out, err = io.StringIO(), io.StringIO()
        argv = ["--inbox", str(inbox or self.inbox), "--repo", str(self.repo), "--tz", "UTC"]
        with redirect_stdout(out), redirect_stderr(err):
            rc = daily_edition.main(argv)
        return rc, json.loads(out.getvalue()) if out.getvalue() else {"error": err.getvalue()}

    def _pushed_files(self) -> list[str]:
        return git(self.remote, "ls-tree", "-r", "--name-only", "main").splitlines()

    def test_publishes_once_and_never_overwrites(self) -> None:
        self._manifest(GOOD)
        rc, report = self._run()
        self.assertEqual((rc, report["pushed"], report["stories"]), (0, True, ["Letter"]))
        first = f"epubs/{report['delivered'][0]}"
        self.assertEqual(sorted(self._pushed_files()), ["README.md", first, "sent.json"])
        self.assertFalse((self.inbox / "manifest.json").exists())
        state = json.loads((self.inbox / "state.json").read_text(encoding="utf-8"))
        self.assertEqual(state["email_message_ids"], ["<a@example.com>"])

        self._manifest(GOOD)
        rc, report = self._run()
        self.assertEqual((rc, report["delivered"], len(report["skipped_duplicate"])), (0, [], 1))

        self._manifest({**GOOD, "email_message_id": "<b@example.com>"})
        rc, report = self._run()
        self.assertEqual(rc, 0)
        self.assertNotEqual(f"epubs/{report['delivered'][0]}", first)

    def test_inbox_cannot_reach_files_or_commands_outside_it(self) -> None:
        secret = self.root / "secret.txt"
        secret.write_text("<p>token</p>", encoding="utf-8")
        (self.inbox / "link.html").symlink_to(secret)
        bad = [
            {"kind": "content", "title": "a", "body_file": str(secret)},
            {"kind": "content", "title": "b", "body_file": "../secret.txt"},
            {"kind": "content", "title": "c", "body_file": "link.html"},
            {"kind": "epub", "title": "d", "epub_path": "../secret.txt"},
            {"kind": "rss", "url": str(secret)},
            {"kind": "url", "url": "file:///etc/passwd"},
            {"kind": "shell", "command": "id"},
        ]
        self._manifest(*bad, GOOD)
        rc, report = self._run()
        self.assertEqual(rc, 0)
        self.assertEqual(report["stories"], ["Letter"])
        self.assertEqual(len(report["errors"]), len(bad))

    def test_manifest_cannot_be_a_link_out_of_the_inbox(self) -> None:
        outside = self.root / "elsewhere.json"
        outside.write_text(json.dumps({"items": [GOOD]}), encoding="utf-8")
        (self.inbox / "manifest.json").symlink_to(outside)
        rc, report = self._run()
        self.assertEqual((rc, report["delivered"]), (1, []))

    def test_files_too_large_for_github_are_not_committed(self) -> None:
        with mock.patch.object(daily_edition, "MAX_FILE_BYTES", 5):
            self._manifest(GOOD)
            rc, report = self._run()
        self.assertEqual((rc, report["delivered"]), (1, []))
        self.assertIn("larger than", report["errors"][0]["error"])
        with mock.patch.object(daily_edition, "MAX_EDITION_BYTES", 5):
            self._manifest(GOOD)
            rc, report = self._run()
        self.assertEqual(rc, 1)
        self.assertIn("too large", report["error"])
        self.assertEqual(git(self.repo, "status", "--porcelain"), "")
        self.assertEqual(self._pushed_files(), ["README.md"])

    def test_private_addresses_stay_blocked(self) -> None:
        with socket.create_server(("127.0.0.1", 0)) as server:
            url = f"http://127.0.0.1:{server.getsockname()[1]}/admin"
            self._manifest({"kind": "url", "url": url}, GOOD)
            rc, report = self._run()
        self.assertEqual(rc, 0)
        self.assertIn("Blocked non-public address", report["skipped_unreadable"][0]["reason"])

    def test_refuses_an_inbox_inside_the_repository(self) -> None:
        nested = self.repo / "inbox"
        nested.mkdir()
        rc, report = self._run(nested)
        self.assertEqual(rc, 1)
        self.assertIn("apart", report["error"])

    def test_failed_commit_leaves_a_clean_clone(self) -> None:
        hook = self.repo / ".git" / "hooks" / "pre-commit"
        hook.write_text("#!/bin/sh\nexit 1\n", encoding="utf-8")
        hook.chmod(0o755)
        self._manifest(GOOD)
        rc, report = self._run()
        self.assertEqual(rc, 1)
        self.assertIn("commit failed", report["error"])
        self.assertEqual(git(self.repo, "status", "--porcelain"), "")
        self.assertTrue((self.inbox / "manifest.json").exists())

    def test_rejected_push_is_sent_by_the_next_run(self) -> None:
        hook = self.remote / "hooks" / "pre-receive"
        hook.write_text("#!/bin/sh\nexit 1\n", encoding="utf-8")
        hook.chmod(0o755)
        self._manifest(GOOD)
        rc, report = self._run()
        self.assertEqual((rc, report["pushed"]), (1, False))
        hook.unlink()
        rc, report = self._run()
        self.assertEqual((rc, report["pushed"]), (0, True))
        self.assertIn("sent.json", self._pushed_files())


if __name__ == "__main__":
    unittest.main()
