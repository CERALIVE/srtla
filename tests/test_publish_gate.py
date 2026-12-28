from pathlib import Path
from runpy import run_path
from unittest import TestCase, main
from unittest.mock import patch

import yaml


REPO_ROOT = Path(__file__).resolve().parents[1]
gate = run_path(
    str(REPO_ROOT / ".github/actions/require-publication-checks/check.py")
)
pending_checks = gate["pending_checks"]
SHA = "a" * 40


class PublicationChecks(TestCase):
    def setUp(self):
        self.runs = {
            "build-check.yml": [
                dict(id=1, head_sha=SHA, head_branch="main", event="push",
                     status="completed", conclusion="success")
            ],
            "static-analysis.yml": [
                dict(id=2, head_sha=SHA, head_branch="main", event="push",
                     status="completed", conclusion="success")
            ],
            "compat-matrix.yml": [
                dict(id=3, head_sha=SHA, head_branch="main", event="push",
                     status="completed", conclusion="success")
            ],
        }
        self.jobs = {
            1: [dict(name=name, head_sha=SHA, conclusion="success")
                for name in ("Build amd64", "Build arm64")],
            2: [dict(name=name, head_sha=SHA, conclusion="success")
                for name in ("clang-tidy", "test")],
            3: [dict(name="Blocking tier", head_sha=SHA, conclusion="success")],
        }

    def get(self, path, **query):
        kind, identifier, endpoint = path.split("/")
        if (kind, endpoint) == ("workflows", "runs"):
            self.assertEqual(
                query, dict(branch="main", event="push", head_sha=SHA, per_page=1)
            )
            return {"workflow_runs": self.runs[identifier]}
        self.assertEqual((kind, endpoint), ("runs", "jobs"))
        self.assertEqual(query, dict(filter="latest", per_page=100))
        return {"jobs": self.jobs[int(identifier)]}

    def test_all_workflows_and_required_jobs_pass_for_this_commit(self):
        self.assertEqual(pending_checks(self.get, SHA), [])

    def test_compat_runs_on_every_main_push(self) -> None:
        workflow = yaml.safe_load((REPO_ROOT / ".github/workflows/compat-matrix.yml").read_text())
        self.assertEqual(workflow.get("on", workflow.get(True))["push"], {"branches": ["main"]})
        self.assertEqual(workflow["jobs"]["compat-blocking-gate"]["name"], "Blocking tier")

    def test_compat_must_finish_for_this_push(self) -> None:
        run = self.runs["compat-matrix.yml"][0]
        for runs in ([], [dict(run, status="in_progress")]):
            self.runs["compat-matrix.yml"] = runs
            self.assertEqual(pending_checks(self.get, SHA), ["compat-matrix.yml"])
        for result in ("cancelled", "failure"):
            self.runs["compat-matrix.yml"] = [dict(run, conclusion=result)]
            with self.assertRaisesRegex(RuntimeError, result):
                pending_checks(self.get, SHA)

    def test_green_compat_requires_exact_blocking_job(self) -> None:
        job = self.jobs[3][0]
        for jobs in ([], [dict(job, name="Informational tier")], [dict(job, head_sha="b" * 40)],
                     *([dict(job, conclusion=c)] for c in ("skipped", "failure", "cancelled"))):
            with self.subTest(jobs=jobs):
                self.jobs[3] = jobs
                with self.assertRaisesRegex(RuntimeError, "no passing job.*Blocking tier"):
                    pending_checks(self.get, SHA)

    def test_missing_compat_times_out_without_publishing(self) -> None:
        self.runs["compat-matrix.yml"] = []
        with (patch.dict(gate["os"].environ, GITHUB_SHA=SHA),
              patch.dict(gate["main"].__globals__, actions_get=self.get),
              patch("time.monotonic", side_effect=[0, 1260, 3600]),
              patch("time.sleep") as wait,
              self.assertRaisesRegex(RuntimeError, "Timed out waiting for compat-matrix.yml")):
            gate["main"]()
        wait.assert_called_once_with(20)

    def test_missing_and_unfinished_workflows_keep_publication_waiting(self):
        self.runs["build-check.yml"] = []
        self.runs["static-analysis.yml"][0]["status"] = "in_progress"
        self.assertCountEqual(
            pending_checks(self.get, SHA), ["build-check.yml", "static-analysis.yml"]
        )

    def test_failed_or_cancelled_workflow_blocks_publication(self):
        for result in ("failure", "cancelled"):
            with self.subTest(result=result):
                self.runs["build-check.yml"][0]["conclusion"] = result
                with self.assertRaisesRegex(RuntimeError, result):
                    pending_checks(self.get, SHA)

    def test_passing_workflow_for_another_commit_or_pr_is_not_proof(self):
        for field, value in (("head_sha", "b" * 40), ("event", "pull_request")):
            with self.subTest(field=field):
                run = self.runs["build-check.yml"][0]
                prior, run[field] = run[field], value
                with self.assertRaisesRegex(RuntimeError, "expected a main-branch push run"):
                    pending_checks(self.get, SHA)
                run[field] = prior

    def test_skipped_job_or_job_from_another_commit_blocks_a_green_run(self):
        self.jobs[1][1]["conclusion"] = "skipped"
        with self.assertRaisesRegex(RuntimeError, "no passing job.*Build arm64"):
            pending_checks(self.get, SHA)
        self.jobs[1][1].update(conclusion="success", head_sha="b" * 40)
        with self.assertRaisesRegex(RuntimeError, "no passing job.*Build arm64"):
            pending_checks(self.get, SHA)


if __name__ == "__main__":
    main()
