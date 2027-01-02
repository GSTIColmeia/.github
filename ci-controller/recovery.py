"""Recovery decisions for the disposable CI pilot; no implicit retries or publication."""
import datetime

def reconcile(attempt, pr, workflow):
    status=attempt.get("status")
    if status not in ("reserved","proposed"):
        return "unchanged"
    if pr.get("state")!="open" or pr.get("base",{}).get("sha")!=attempt.get("base"):
        return "obsolete"
    if status=="reserved":
        if not attempt.get("orchestrator_run_id") or workflow is None:
            return "needs-investigation"
        if workflow.get("id")!=attempt["orchestrator_run_id"]:
            return "needs-investigation"
        if workflow.get("status")!="completed":
            return "wait"
        return "interrupted"
    if pr.get("head",{}).get("sha")==attempt.get("head"):
        return "resume-publish"
    return "verify-commit-before-reconcile"
