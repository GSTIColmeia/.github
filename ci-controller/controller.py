"""Colmeia CI controller pilot: deterministic policy and persistent PR ledger.

Does not execute project code or call a model. Intended for a trusted workflow.
"""
import argparse
import base64
import hashlib
import json
import os
import re
import urllib.error
import urllib.parse
import urllib.request

MARKER = "<!-- colmeia-ci-controller-v1 -->"
ALIASES = {"simple": "AI-CI-Fix", "complex": "AI-CI-Complex"}
MAX_PROPOSALS = 3
MAX_SAME_ERROR = 2
PILOT_REPO = "GSTIColmeia/ci-poc"
PILOT_BASE = "poc-central-base"
PILOT_WORKFLOW = ".github/workflows/ci-v2-pilot.yml"
PILOT_FILES = {"sum.mjs"}
SHA = re.compile(r"^[a-f0-9]{40}$")
EMPTY = {"version": 1, "attempts": []}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def digest(value):
    return hashlib.sha256(value.encode("utf-8")).hexdigest()


def decide(pr, run, jobs, paths, ledger):
    """Return deterministic disposition; never classify infrastructure as code."""
    if pr.get("state") != "open" or pr.get("draft"):
        return {"action": "ignore", "reason": "closed-or-draft"}
    head, base = pr["head"]["sha"], pr["base"]["sha"]
    if (not SHA.fullmatch(head) or not SHA.fullmatch(base)
            or pr["head"]["repo"]["full_name"] != PILOT_REPO
            or pr["base"]["repo"]["full_name"] != PILOT_REPO
            or pr["base"]["ref"] != PILOT_BASE):
        return {"action": "ignore", "reason": "outside-pilot"}
    if (run.get("event") != "pull_request" or run.get("status") != "completed"
            or run.get("path", "").split("@", 1)[0] != PILOT_WORKFLOW):
        return {"action": "ignore", "reason": "untrusted-run"}
    if run.get("head_sha") != head:
        return {"action": "ignore", "reason": "stale-head"}
    associated = run.get("pull_requests", [])
    if not any(p.get("number") == pr["number"] and
               p.get("head", {}).get("sha") == head and
               p.get("base", {}).get("sha") == base for p in associated):
        return {"action": "ignore", "reason": "unverified-base-or-pr"}
    if run.get("conclusion") == "success":
        return {"action": "ignore", "reason": "green"}
    if run.get("conclusion") != "failure":
        return {"action": "defer", "reason": "non-code-conclusion"}
    by_name = {j["name"]: j for j in jobs}
    if len(by_name) != len(jobs):
        return {"action": "defer", "reason": "duplicate-job-names"}
    for name in ("ci / plan", "ci / heavy", "ci / ci-ok"):
        if name not in by_name:
            return {"action": "defer", "reason": "missing-job"}
    if by_name["ci / plan"]["conclusion"] != "success":
        return {"action": "defer", "reason": "contract-or-plan-failure"}
    if by_name["ci / ci-ok"]["conclusion"] != "failure":
        return {"action": "defer", "reason": "gate-not-failed"}
    if not paths or not set(paths).issubset(PILOT_FILES):
        return {"action": "defer", "reason": "outside-source-allowlist"}
    heavy = by_name["ci / heavy"]
    if (heavy["conclusion"] != "failure" or not any(
            s.get("name") == "Validate and build" and s.get("conclusion") == "failure"
            for s in heavy.get("steps", []))):
        return {"action": "defer", "reason": "no-reproducible-candidate"}
    # A failing build merely qualifies for preflight; it is not proof of a code bug.
    attempts = ledger["attempts"]
    key = f'{run["id"]}:{head}'
    if any(a["key"] == key for a in attempts):
        return {"action": "ignore", "reason": "duplicate-event"}
    if any(a["status"] == "reserved" for a in attempts):
        return {"action": "defer", "reason": "active-reservation"}
    proposals = sum(a["status"] in ("proposed", "published", "rejected") for a in attempts)
    if proposals >= MAX_PROPOSALS or len(attempts) >= 6:
        return {"action": "stop", "reason": "budget-exhausted"}
    return {"action": "preflight", "reason": "candidate-not-yet-reproduced",
            "key": key, "head": head, "base": base, "run_id": run["id"]}


def reserve(decision, ledger, signature, reproduction):
    """Require deterministic reproduction before allocating an alias or budget."""
    require(decision["action"] == "preflight", "invalid decision")
    require(reproduction == "deterministic-failure", "do not repair infrastructure")
    require(isinstance(signature, str) and re.fullmatch(r"[a-f0-9]{64}", signature), "invalid signature")
    attempts = ledger["attempts"]
    require(not any(a["key"] == decision["key"] for a in attempts), "duplicate reservation")
    require(not any(a["status"] == "reserved" for a in attempts), "active reservation")
    prior = [a for a in attempts if a.get("signature") == signature and
             a["status"] in ("proposed", "published", "rejected")]
    proposals = sum(a["status"] in ("proposed", "published", "rejected") for a in attempts)
    require(proposals < MAX_PROPOSALS and len(prior) < MAX_SAME_ERROR and len(attempts) < 6,
            "attempt budget exhausted")
    role = "complex" if prior else "simple"
    record = {"key": decision["key"], "head": decision["head"], "base": decision["base"],
              "run_id": decision["run_id"], "signature": signature,
              "alias": ALIASES[role], "status": "reserved"}
    attempts.append(record)
    return record


def complete(ledger, key, status, proposal_hash=None):
    require(status in ("infra", "unavailable", "proposed", "rejected"), "invalid transition")
    record = next((a for a in ledger["attempts"] if a["key"] == key), None)
    require(record is not None and record["status"] == "reserved", "not reserved")
    if status in ("proposed", "rejected"):
        require(isinstance(proposal_hash, str) and re.fullmatch(r"[a-f0-9]{64}", proposal_hash), "missing proposal hash")
        record["proposal_hash"] = proposal_hash
    record["status"] = status


def validate_patch(pr, record, candidate):
    """Publisher checks candidate as data, not executable code."""
    require(pr.get("state") == "open" and not pr.get("draft"), "PR no longer eligible")
    require(pr["head"]["repo"]["full_name"] == PILOT_REPO and pr["base"]["repo"]["full_name"] == PILOT_REPO
            and pr["base"]["ref"] == PILOT_BASE and pr["head"]["ref"] != PILOT_BASE,
            "wrong target")
    require(pr["head"]["sha"] == record["head"] and pr["base"]["sha"] == record["base"],
            "stale SHA")
    require(record["status"] == "proposed", "proposal not recorded")
    require(isinstance(candidate, dict) and set(candidate) == {"files", "preflight", "posttest"},
            "invalid candidate")
    require(candidate["preflight"] == "failed" and candidate["posttest"] == "passed",
            "regression not proven")
    fs = candidate["files"]
    require(isinstance(fs, dict) and fs and set(fs).issubset(PILOT_FILES), "forbidden file")
    for content in fs.values():
        require(isinstance(content, str) and 0 < len(content.encode()) <= 256 and "\x00" not in content,
                "invalid source content")
    canonical = json.dumps(candidate, sort_keys=True, separators=(",", ":"))
    require(digest(canonical) == record["proposal_hash"], "candidate digest mismatch")
    return {"branch": {"repositoryNameWithOwner": PILOT_REPO, "branchName": pr["head"]["ref"]},
            "expectedHeadOid": record["head"],
            "message": {"headline": "fix(ci): apply validated correction"},
            "fileChanges": {"additions": [{"path": p, "contents": base64.b64encode(v.encode()).decode()}
                                          for p, v in sorted(fs.items())]}}


class GitHub:
    def __init__(self, token):
        require(bool(token), "missing GitHub credential")
        self.token = token

    def call(self, method, path, body=None):
        require(path.startswith("/") and not path.startswith("//"), "bad API path")
        request = urllib.request.Request("https://api.github.com" + path,
            data=None if body is None else json.dumps(body).encode(),
            headers={"Authorization": "Bearer " + self.token, "Accept": "application/vnd.github+json",
                     "X-GitHub-Api-Version": "2022-11-28", "Content-Type": "application/json",
                     "User-Agent": "colmeia-ci-controller"}, method=method)
        try:
            with urllib.request.urlopen(request, timeout=20) as response:
                return json.load(response)
        except urllib.error.HTTPError as exc:
            detail = ""
            try:
                message = json.loads(exc.read()).get("message", "")
                if message in ("Resource not accessible by integration", "Resource not accessible by personal access token", "Must have admin rights to Repository.", "Not Found", "API rate limit exceeded"):
                    detail = ": " + message
            except (ValueError, AttributeError):
                pass
            raise RuntimeError(f"GitHub HTTP {exc.code}{detail}") from None

    def pages(self, path, key=None):
        data = []
        for i in range(1, 11):
            response = self.call("GET", path + ("&" if "?" in path else "?") + f"per_page=100&page={i}")
            page = response[key] if key else response
            data.extend(page)
            if len(page) < 100:
                return data
        raise RuntimeError("pagination ceiling; stop")


def inspect(api, pr_number, run_id):
    root = "/repos/" + PILOT_REPO
    pr = api.call("GET", f"{root}/pulls/{pr_number}")
    run = api.call("GET", f"{root}/actions/runs/{run_id}")
    jobs = api.pages(f"{root}/actions/runs/{run_id}/jobs", "jobs")
    paths = [f["filename"] for f in api.pages(f"{root}/pulls/{pr_number}/files")]
    # Only the GitHub Actions bot may own the state marker. Never accept user comments.
    comments = api.pages(f"{root}/issues/{pr_number}/comments")
    matches = [c for c in comments if c.get("user", {}).get("login") == "github-actions[bot]"
               and c.get("user", {}).get("type") == "Bot" and c.get("body", "").startswith(MARKER + "\n")]
    require(len(matches) <= 1, "duplicate trusted ledger; stop")
    comment = matches[0] if matches else None
    ledger = json.loads(comment["body"][len(MARKER):]) if comment else {"version": 1, "attempts": []}
    require(ledger.get("version") == 1 and isinstance(ledger.get("attempts"), list), "malformed ledger")
    return pr, run, jobs, paths, ledger, comment


def save_ledger(api, pr_number, ledger, comment):
    body = MARKER + "\n" + json.dumps(ledger, sort_keys=True, separators=(",", ":"))
    root = "/repos/" + PILOT_REPO
    if comment:
        return api.call("PATCH", f"{root}/issues/comments/{comment['id']}", {"body": body})
    return api.call("POST", f"{root}/issues/{pr_number}/comments", {"body": body})


def publish(api, pr, record, candidate):
    # The caller MUST pass a dedicated GitHub App installation token, never GITHUB_TOKEN.
    variables = {"input": validate_patch(pr, record, candidate)}
    query = "mutation($input: CreateCommitOnBranchInput!) { createCommitOnBranch(input: $input) { commit { oid } } }"
    result = api.call("POST", "/graphql", {"query": query, "variables": variables})
    require(not result.get("errors"), "atomic publish refused")
    oid = result["data"]["createCommitOnBranch"]["commit"]["oid"]
    require(SHA.fullmatch(oid), "invalid commit response")
    return oid


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--pr", type=int, required=True)
    parser.add_argument("--run", type=int, required=True)
    args = parser.parse_args()
    require(os.environ.get("GITHUB_REPOSITORY") == PILOT_REPO, "outside pilot repository")
    api = GitHub(os.environ.get("GH_TOKEN"))
    pr, run, jobs, paths, ledger, _ = inspect(api, args.pr, args.run)
    print(json.dumps(decide(pr, run, jobs, paths, ledger), sort_keys=True))


if __name__ == "__main__":
    main()

