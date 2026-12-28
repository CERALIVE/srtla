import json
import os
import time
from urllib.parse import urlencode
from urllib.request import Request, urlopen


REQUIRED = {
    "build-check.yml": ("Build amd64", "Build arm64"),
    "static-analysis.yml": ("clang-tidy", "test"),
    "compat-matrix.yml": ("Blocking tier",),
}


def pending_checks(get, sha):
    pending = []
    for workflow, required_jobs in REQUIRED.items():
        runs = get(
            f"workflows/{workflow}/runs",
            branch="main",
            event="push",
            head_sha=sha,
            per_page=1,
        )["workflow_runs"]
        if not runs:
            pending.append(workflow)
            continue
        run = runs[0]
        if (run["head_sha"], run["head_branch"], run["event"]) != (sha, "main", "push"):
            raise RuntimeError(f"{workflow}: expected a main-branch push run for {sha}")
        if run["status"] != "completed":
            pending.append(workflow)
            continue
        if run["conclusion"] != "success":
            raise RuntimeError(f"{workflow} run {run['id']}: {run['conclusion']}")

        # The latest result of every job is needed even after a partial rerun.
        jobs = get(f"runs/{run['id']}/jobs", filter="latest", per_page=100)
        passed = {
            job["name"]
            for job in jobs["jobs"]
            if job["head_sha"] == sha and job["conclusion"] == "success"
        }
        missing = set(required_jobs) - passed
        if missing:
            raise RuntimeError(f"{workflow} run {run['id']}: no passing job for {sorted(missing)}")
    return pending


def actions_get(path, **query):
    base = f"{os.environ['GITHUB_API_URL']}/repos/{os.environ['GITHUB_REPOSITORY']}/actions"
    request = Request(
        f"{base}/{path}?{urlencode(query)}",
        headers={
            "Accept": "application/vnd.github+json",
            "Authorization": f"Bearer {os.environ['GH_TOKEN']}",
            "X-GitHub-Api-Version": "2022-11-28",
        },
    )
    with urlopen(request, timeout=15) as response:
        return json.load(response)


def main():
    sha = os.environ["GITHUB_SHA"]
    # Allow for cold sender image builds and queued matrix legs.
    until = time.monotonic() + 60 * 60
    while True:
        pending = pending_checks(actions_get, sha)
        if not pending:
            print(f"Build Check, Static Analysis and Blocking tier passed for {sha}", flush=True)
            return
        if time.monotonic() >= until:
            raise RuntimeError(f"Timed out waiting for {', '.join(pending)} on {sha}")
        print(f"Waiting for {', '.join(pending)} on {sha}", flush=True)
        time.sleep(20)


if __name__ == "__main__":
    main()
