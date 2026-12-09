#!/usr/bin/env python3
"""Send a GitHub-style `workflow_run` failure event to the Kettu webhook.

Used by the CI and Release workflows when a run fails. Reads everything from the environment:

- KETTU_WEBHOOK_URL (skips quietly when empty), KETTU_WEBHOOK_SECRET (optional, signs the body)
- PR_NUMBER and PR_TITLE (optional, pull request runs)
- RELEASE_VERSION (optional, release runs)
- the standard GITHUB_* variables of the run
"""

import hashlib
import hmac
import json
import os
import sys
import urllib.request
import uuid


def main() -> int:
    url = os.environ.get("KETTU_WEBHOOK_URL", "").strip()
    if not url:
        print("Skipping Kettu failure notification (KETTU_WEBHOOK_URL not configured).")
        return 0

    repo = os.environ.get("GITHUB_REPOSITORY", "")
    run_id = os.environ.get("GITHUB_RUN_ID", "0")
    run_number = os.environ.get("GITHUB_RUN_NUMBER", "0")
    server_url = os.environ.get("GITHUB_SERVER_URL", "https://github.com")
    head_branch = os.environ.get("GITHUB_HEAD_REF") or os.environ.get("GITHUB_REF_NAME", "")

    workflow_run = {
        "id": int(run_id or "0"),
        "run_number": int(run_number or "0"),
        "name": os.environ.get("GITHUB_WORKFLOW", ""),
        "event": os.environ.get("GITHUB_EVENT_NAME", ""),
        "status": "completed",
        "conclusion": "failure",
        "head_branch": head_branch,
        "head_sha": os.environ.get("GITHUB_SHA", ""),
        "actor": {"login": os.environ.get("GITHUB_ACTOR", "")},
        "html_url": f"{server_url}/{repo}/actions/runs/{run_id}",
    }

    pr_number = os.environ.get("PR_NUMBER", "").strip()
    if pr_number:
        workflow_run["pull_requests"] = [
            {
                "number": int(pr_number),
                "title": os.environ.get("PR_TITLE", ""),
            }
        ]

    payload = {
        "action": "completed",
        "repository": {"full_name": repo},
        "workflow_run": workflow_run,
    }

    release_version = os.environ.get("RELEASE_VERSION", "").strip()
    if release_version:
        payload["release_version"] = release_version

    body = json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    headers = {
        "Content-Type": "application/json",
        "User-Agent": "GitHub-Actions-Kettu-Notify",
        "X-GitHub-Event": "workflow_run",
        "X-GitHub-Delivery": str(uuid.uuid4()),
    }

    secret = os.environ.get("KETTU_WEBHOOK_SECRET", "")
    if secret:
        sig = hmac.new(secret.encode("utf-8"), body, hashlib.sha256).hexdigest()
        headers["X-Hub-Signature-256"] = f"sha256={sig}"

    req = urllib.request.Request(url, data=body, headers=headers, method="POST")
    with urllib.request.urlopen(req, timeout=15) as resp:
        print(f"Kettu failure notification sent (HTTP {resp.status}).")
    return 0


if __name__ == "__main__":
    sys.exit(main())
