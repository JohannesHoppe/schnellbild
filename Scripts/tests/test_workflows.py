"""Tests of the workflows' own shell: which build "Finish Mac release"
completes (the step `find` of .github/workflows/mac-release.yml, run as GitHub
runs it, with stand-ins for gh and git), and what every workflow keeps to.

    python3 -I -m unittest discover -s Scripts/tests
"""
import json
import os
import re
import subprocess
import tempfile
import textwrap
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
WORKFLOWS = ROOT / ".github" / "workflows"
REPO = "owner/repo"
SHA = "a" * 40
OTHER = "b" * 40
WORKFLOW = 77

# Stands in for GitHub's command: answers `gh api`, `gh run list` and
# `gh release view` from answers.json, through jq as gh does with -q; no
# answer there is a failed lookup
GH = """#!/usr/bin/env python3
import json, os, subprocess, sys
args = sys.argv[1:]
answers = json.load(open(os.environ["ANSWERS"]))
if args[0] == "api":
    key = next(a for a in args[1:] if a.startswith("repos/")).split("?")[0]
elif args[:2] == ["run", "list"]:
    key = "run list " + args[args.index("-b") + 1]
else:
    key = " ".join(args[:3])
if key not in answers:
    sys.exit("gh: HTTP 404: " + key)
text = json.dumps(answers[key])
if "-q" not in args:
    print(text)
else:
    sys.exit(subprocess.run(["jq", "-r", args[args.index("-q") + 1]], input=text, text=True).returncode)
"""
GIT = """#!/bin/bash
[ "$1" = ls-remote ] || exit 1
printf '%s' "$REFS"
"""


def script(workflow, step):
    """The `run: |` script of the step that begins with the line `step`."""
    lines = (WORKFLOWS / workflow).read_text(encoding="utf-8").split("\n")
    start = next(i for i, line in enumerate(lines) if line.strip() == step)
    run = next(i for i in range(start, len(lines)) if lines[i].strip() == "run: |")
    indent = len(lines[run]) - len(lines[run].lstrip())
    body = []
    for line in lines[run + 1:]:
        if line.strip() and len(line) - len(line.lstrip()) <= indent:
            break
        body.append(line)
    return textwrap.dedent("\n".join(body))


class FindTheBuildToFinish(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name)
        for name, source in (("gh", GH), ("git", GIT)):
            (self.folder / name).write_text(source)
            (self.folder / name).chmod(0o755)
        self.answers = {
            f"repos/{REPO}/actions/workflows/release.yml": {"id": WORKFLOW},
            f"repos/{REPO}/releases": [self.release("v1.2.3")],
            "release view v1.2.3": {"assets": []},
        }
        self.refs = f"{SHA}\trefs/tags/v1.2.3\n"

    @staticmethod
    def release(tag):
        return {"tag_name": tag, "draft": False, "prerelease": False, "assets": []}

    def run_of(self, number, branch="v1.2.3", event="push", repo=REPO, sha=SHA, status="behind"):
        """A run of release.yml that kept its submitted DMG; `status` is
        GitHub's comparison of its commit with main (None: the lookup fails)."""
        run = {"id": number, "head_repository": {"full_name": repo}, "event": event, "head_branch": branch,
               "head_sha": sha, "workflow_id": WORKFLOW}
        self.answers[f"repos/{REPO}/actions/runs/{number}"] = run
        self.answers[f"repos/{REPO}/actions/runs/{number}/artifacts"] = {
            "artifacts": [{"id": number * 10, "name": "macos-signed", "expired": False}]}
        if status:
            self.answers[f"repos/{REPO}/compare/main...{sha}"] = {"status": status}
        return run

    def find(self, run=""):
        """The step's status and what it hands on to the job `finish`."""
        (self.folder / "answers.json").write_text(json.dumps(self.answers))
        output = self.folder / "output"
        output.write_text("")
        result = subprocess.run(
            ["bash", "-e", "-c", script("mac-release.yml", "- id: find")], cwd=ROOT, capture_output=True, text=True,
            env={**os.environ, "PATH": f"{self.folder}:{os.environ['PATH']}", "ANSWERS": str(self.folder / "answers.json"),
                 "REFS": self.refs, "R": REPO, "EVENT_RUN": "", "INPUT_RUN": str(run), "GITHUB_OUTPUT": str(output)})
        self.log = result.stdout + result.stderr
        return result.returncode, dict(line.split("=", 1) for line in output.read_text().splitlines())

    def test_a_release_tag_on_main_is_finished(self):
        for status in ("identical", "behind"):
            self.run_of(5, status=status)
            self.assertEqual(self.find(5), (0, {"run_id": "5", "artifact_id": "50", "sha": SHA, "tag": "v1.2.3"}), self.log)

    def test_a_release_tag_on_a_commit_main_lacks_is_refused(self):
        for status in ("ahead", "diverged"):
            self.run_of(5, status=status)
            self.assertEqual(self.find(5), (1, {}), self.log)
            self.assertIn("isn't on main", self.log)

    def test_a_failed_comparison_ends_red(self):
        self.run_of(5, status=None)
        status, output = self.find(5)
        self.assertNotEqual(status, 0)
        self.assertEqual(output, {})

    def test_a_moved_tag_is_refused(self):
        self.run_of(5)
        self.refs = f"{OTHER}\trefs/tags/v1.2.3\n"
        self.assertEqual(self.find(5), (1, {}), self.log)
        # An annotated tag counts by the commit it points at
        self.refs = f"{OTHER}\trefs/tags/v1.2.3\n{SHA}\trefs/tags/v1.2.3^{{}}\n"
        self.assertEqual(self.find(5)[0], 0, self.log)

    def test_a_build_by_hand_is_finished_only_on_main(self):
        self.run_of(5, branch="main", event="workflow_dispatch")
        self.assertEqual(self.find(5), (0, {"run_id": "5", "artifact_id": "50", "sha": SHA, "tag": ""}), self.log)
        self.run_of(5, branch="main", event="workflow_dispatch", status="diverged")
        self.assertEqual(self.find(5), (1, {}), self.log)
        self.run_of(5, branch="topic", event="workflow_dispatch")
        self.assertEqual(self.find(5), (1, {}), self.log)

    def test_a_release_with_its_dmg_is_left_alone(self):
        self.run_of(5)
        self.answers["release view v1.2.3"] = {"assets": [{"name": "Schnellbild.dmg"}]}
        self.assertEqual(self.find(5), (0, {}), self.log)

    def test_the_schedule_passes_over_a_forks_runs(self):
        forks = [self.run_of(n, event="pull_request", repo="fork/repo") for n in range(20, 8, -1)]
        runs = f"repos/{REPO}/actions/workflows/release.yml/runs"
        for event in ("push", "workflow_dispatch"):
            self.answers[runs] = {"workflow_runs": forks + [self.run_of(5, event=event)]}
            status, output = self.find()
            self.assertEqual((status, output.get("run_id")), (0, "5"), self.log)

    def test_the_schedule_takes_a_build_on_main_without_a_release_waiting(self):
        self.answers[f"repos/{REPO}/releases"] = []
        self.answers["run list main"] = [{"databaseId": 5, "updatedAt": "2999-01-01T00:00:00Z"}]
        self.run_of(5, branch="main", event="workflow_dispatch")
        self.assertEqual(self.find()[1].get("run_id"), "5", self.log)
        self.answers["run list main"] = []
        self.assertEqual(self.find(), (0, {}), self.log)


class StartJobsWithoutARunnerAgain(unittest.TestCase):
    """The step of ci-rerun.yml: the newest run of CI, of "Reproducible
    build" and of the releases, each started again only when its jobs merely
    got no runner."""
    RUNS = ("ci.yml?event=push&branch=main", "reproducible.yml?event=push&branch=main",
            "release.yml?event=push", "release.yml?event=workflow_dispatch&branch=main")
    # Answers by the whole question: release.yml is asked twice
    GH = GH.replace('.split("?")[0]', '.replace("&per_page=1", "")').replace('if args[0] == "api":', """if args[:2] == ["run", "rerun"]:
    open(os.environ["STARTED"], "a").write(" ".join(args[2:4]) + "\\n")
    sys.exit()
if args[0] == "api":""")

    def rerun(self, *runs, event="schedule", attempt=1):
        """The runs started again; one for each of RUNS, given as (conclusion,
        exit status of ci_without_runner.sh) or None, with the ids 1 to 4."""
        with tempfile.TemporaryDirectory() as temp:
            folder = Path(temp)
            (folder / "Scripts").mkdir()
            why = "".join(f"[ $1 != {n} ] || exit {run[1]}\n" for n, run in enumerate(runs, 1) if run)
            for path, text in (("gh", self.GH), ("sleep", "#!/bin/bash\n"), ("Scripts/ci_without_runner.sh", "#!/bin/bash\n" + why)):
                (folder / path).write_text(text)
                (folder / path).chmod(0o755)
            answers = {}
            for n, (question, run) in enumerate(zip(self.RUNS, runs, strict=True), 1):
                name, _, query = question.partition("?")
                answers[f"repos/{REPO}/actions/workflows/{name}/runs?{query}"] = {"workflow_runs": [
                    {"id": n, "run_attempt": attempt, "status": "completed" if run[0] else "waiting",
                     "conclusion": run[0]}] if run else []}
            (folder / "answers.json").write_text(json.dumps(answers))
            started = folder / "started"
            started.touch()
            step = script("ci-rerun.yml", "- env:")
            result = subprocess.run(["bash", "-e", "-c", step], cwd=folder, text=True, capture_output=True, env={
                **os.environ, "PATH": f"{folder}:{os.environ['PATH']}", "ANSWERS": str(folder / "answers.json"),
                "STARTED": str(started), "R": REPO, "EVENT": event})
            return result.returncode, started.read_text().splitlines(), result.stdout + result.stderr

    def test_each_of_them_starts_again(self):
        without = ("failure", 0)
        for event in ("schedule", "workflow_run"):
            status, started, log = self.rerun(without, without, without, without, event=event)
            self.assertEqual((status, started), (0, [f"{n} --failed" for n in (1, 2, 3, 4)]), log)

    def test_one_that_passed_or_failed_for_real_stays(self):
        status, started, log = self.rerun(("failure", 1), ("failure", 0), ("failure", 1), None)
        self.assertEqual((status, started), (0, ["2 --failed"]), log)
        status, started, log = self.rerun(("success", 0), ("failure", 3), ("success", 0), ("failure", 0))
        self.assertEqual((status, started), (0, ["4 --failed"]), log)

    def test_a_release_waiting_for_its_approval_is_left_alone(self):
        status, started, log = self.rerun(("success", 0), ("success", 0), (None, 0), None)
        self.assertEqual((status, started), (0, []), log)

    def test_githubs_limit_of_reruns_ends_it(self):
        status, started, log = self.rerun(None, None, ("failure", 0), None, attempt=51)
        self.assertEqual((status, started), (0, []), log)
        self.assertIn("50 times", log)

    def test_no_answer_from_github_ends_red(self):
        status, started, log = self.rerun(("failure", 2), ("success", 0), ("failure", 0), None)
        self.assertEqual((status, started), (1, []), log)


class WaitForCI(unittest.TestCase):
    """The step of release.yml's job `gate`: a tag waits for CI's run."""
    def gate(self, answers):
        """The step's status and output; each lookup of CI's run gets the
        next of `answers`: (status, conclusion), or None for a failed one."""
        with tempfile.TemporaryDirectory() as temp:
            folder = Path(temp)
            (folder / "Scripts").mkdir()
            gh = """#!/usr/bin/env python3
import json, os, sys
if "releases/tags" in " ".join(sys.argv):
    sys.exit("gh: HTTP 404")
left = json.load(open(os.environ["ANSWERS"]))
answer = left.pop(0)
json.dump(left, open(os.environ["ANSWERS"], "w"))
if answer is None:
    sys.exit("gh: HTTP 502")
print("7", *answer, sep="\\t")
"""
            for path, text in (("gh", gh), ("sleep", "#!/bin/bash\n"), ("Scripts/ci_without_runner.sh", "#!/bin/bash\nexit 1\n")):
                (folder / path).write_text(text)
                (folder / path).chmod(0o755)
            (folder / "answers.json").write_text(json.dumps(answers))
            result = subprocess.run(["bash", "-e", "-c", script("release.yml", "- env:")], cwd=folder, text=True, capture_output=True, env={
                **os.environ, "PATH": f"{folder}:{os.environ['PATH']}", "ANSWERS": str(folder / "answers.json"),
                "R": REPO, "SHA": SHA, "REF_TYPE": "tag", "REF_NAME": "v1.2.3", "RUNNER_TEMP": temp})
            return result.returncode, result.stdout + result.stderr

    def test_a_few_failed_lookups_dont_end_it(self):
        running, green = ("in_progress", ""), ("completed", "success")
        status, log = self.gate([running] + [None] * 9 + [running] + [None] * 9 + [green])
        self.assertEqual(status, 0, log)

    def test_ten_in_a_row_or_a_red_run_do(self):
        status, log = self.gate([None] * 10)
        self.assertEqual(status, 1, log)
        self.assertIn("ten times in a row", log)
        status, log = self.gate([("completed", "failure")])
        self.assertEqual(status, 1, log)
        self.assertIn("no release", log)


class EveryWorkflow(unittest.TestCase):
    def test_no_checkout_keeps_the_token(self):
        checked = 0
        for path in WORKFLOWS.glob("*.yml"):
            steps = re.split(r"\n(?=\s*- )", path.read_text(encoding="utf-8"))
            for step in steps:
                if "uses: actions/checkout@" in step:
                    checked += 1
                    self.assertRegex(step, r"\n\s+persist-credentials: false(\n|$)", path.name)
        self.assertGreater(checked, 15)

    def test_only_the_approved_jobs_see_a_secret(self):
        """The environment "release" asks for an approval: one job a release
        and one a Store upload, and the two started by hand."""
        approved, secret = set(), set()
        for path in WORKFLOWS.glob("*.yml"):
            jobs = path.read_text(encoding="utf-8").split("\njobs:\n")[1]
            for name, body in re.findall(r"(?ms)^  ([\w-]+):\n(.*?)(?=^  [\w-]+:\n|\Z)", jobs):
                if re.search(r"(?m)^    environment: release$", body):
                    approved.add(f"{path.stem}/{name}")
                if "secrets." in body:
                    secret.add(f"{path.stem}/{name}")
        self.assertEqual(approved, {"release/sign", "appstore/store", "appstore-prices/prices", "notary-status/status"})
        self.assertEqual(secret, approved)

    def test_no_package_is_installed_beside_the_certificate(self):
        text = (WORKFLOWS / "release.yml").read_text(encoding="utf-8")
        build, sign = text.split("\n  build:\n")[1].split("\n  sign:\n")
        for needed in ("pip", "package_dmg.sh dmg", "check_app_starts.sh"):
            self.assertIn(needed, build)
            self.assertNotIn(needed, sign)

    def test_the_comparison_builds_with_the_releases_xcode(self):
        chosen = re.search(r'15\) version="([^"]+)"', (ROOT / "Scripts/select_xcode.sh").read_text(encoding="utf-8"))
        compared = re.search(r'XCODE_VERSION: "([^"]+)"', (WORKFLOWS / "reproducible.yml").read_text(encoding="utf-8"))
        self.assertEqual(chosen.group(1), compared.group(1))

    def test_a_skipped_run_takes_no_place_among_the_reruns(self):
        text = (WORKFLOWS / "ci-rerun.yml").read_text(encoding="utf-8")
        self.assertNotRegex(text, r"(?m)^concurrency:")
        self.assertRegex(text, r"(?m)^    concurrency:\n      group: ci-rerun$")


if __name__ == "__main__":
    unittest.main()
