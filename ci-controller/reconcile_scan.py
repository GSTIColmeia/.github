"""Read-only periodic scan of pilot correction reservations."""
import json
import os
import controller as c
from recovery import reconcile

def scan(api):
    root="/repos/"+c.PILOT_REPO
    prs=api.pages(root+"/pulls?state=open")
    output=[]
    for pr in prs:
        if pr.get("base",{}).get("ref")!=c.PILOT_BASE:
            continue
        comments=api.pages(f"{root}/issues/{pr['number']}/comments")
        matches=[x for x in comments if x.get("user",{}).get("login")=="github-actions[bot]" and x.get("user",{}).get("type")=="Bot" and x.get("body","").startswith(c.MARKER+"\n")]
        if len(matches)>1:
            output.append({"pr":pr["number"],"state":"duplicate-ledger"}); continue
        if not matches: continue
        try:
            ledger=json.loads(matches[0]["body"][len(c.MARKER):])
            c.require(ledger.get("version")==1 and isinstance(ledger.get("attempts"),list),"bad ledger")
            for attempt in ledger["attempts"]:
                if attempt.get("status") not in ("reserved","proposed"): continue
                run_id=attempt.get("orchestrator_run_id")
                run=api.call("GET",f"{root}/actions/runs/{int(run_id)}") if run_id else None
                state=reconcile(attempt,pr,run)
                output.append({"pr":pr["number"],"key":attempt.get("key"),"state":state})
        except (ValueError,TypeError,KeyError,RuntimeError) as exc:
            output.append({"pr":pr["number"],"state":"scan-error","error":type(exc).__name__})
    return output

def main():
    c.require(os.environ.get("GITHUB_REPOSITORY")==c.PILOT_REPO,"outside pilot")
    result=scan(c.GitHub(os.environ.get("GH_TOKEN")))
    print(json.dumps(result,sort_keys=True))
    with open(os.environ["GITHUB_STEP_SUMMARY"],"a") as f:
        f.write("## Pilot reconciliation (read-only)\n\n")
        if not result: f.write("No active reservations or proposals.\n")
        for entry in result:
            f.write("- PR #{}: {}\n".format(entry["pr"],entry["state"]))
    if any(x["state"] in ("scan-error","duplicate-ledger") for x in result):
        raise SystemExit("scan incomplete")

if __name__=="__main__":
    main()
