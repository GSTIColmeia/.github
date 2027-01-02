"""Automerge exclusively on disposable ci-poc fixture branches."""
import os, json
import controller as c
from review import merge_policy, base_healthy

def choose_base_run(api,base):
    root="/repos/"+c.PILOT_REPO
    runs=api.pages(f"{root}/actions/runs?event=push&head_sha={base}", "workflow_runs")
    for run in runs:
        if base_healthy(api,{"base":{"sha":base}},run["id"]):
            return run["id"]
    return None

def clean_review(comments,head):
    marker="<!-- colmeia-ci-review-v1 -->"
    matches=[x for x in comments if x.get("user",{}).get("login")=="github-actions[bot]"
             and x.get("user",{}).get("type")=="Bot" and x.get("body","").startswith(marker+"\n")]
    if len(matches)!=1: return False
    try:
        review=json.loads(matches[0]["body"][len(marker):])
        return review.get("head")==head and review.get("status")=="reviewed" and review.get("findings")==[]
    except (ValueError,TypeError,AttributeError): return False

def main():
    c.require(os.environ.get("GITHUB_REPOSITORY")==c.PILOT_REPO,"outside pilot")
    n=int(os.environ["PR_NUMBER"]); run_id=int(os.environ["RUN_ID"])
    api=c.GitHub(os.environ["GH_TOKEN"])
    pr,run,jobs,paths,ledger,_=c.inspect(api,n,run_id)
    c.require(pr["head"]["ref"].startswith("poc-auto-merge-"),"branch not opted in")
    c.require(not pr.get("draft"),"draft")
    base_run=choose_base_run(api,pr["base"]["sha"])
    healthy=base_run is not None
    result=merge_policy(pr,run,jobs,paths,ledger,main_healthy=healthy)
    c.require(result=="eligible","merge not eligible: "+result)
    current=api.call("GET",f"/repos/{c.PILOT_REPO}/pulls/{n}")
    c.require(current["state"]=="open" and current["head"]["sha"]==pr["head"]["sha"]
              and current["base"]["sha"]==pr["base"]["sha"] and current.get("mergeable") is True,"PR or base changed")
    comments=api.pages(f"/repos/{c.PILOT_REPO}/issues/{n}/comments")
    c.require(clean_review(comments,current["head"]["sha"]),"review missing, incomplete, or findings present")
    token=os.environ.get("APP_TOKEN","")
    c.require(token and token!=os.environ["GH_TOKEN"],"separate app token required")
    app=c.GitHub(token)
    repos=app.call("GET","/installation/repositories?per_page=100")
    c.require(repos.get("total_count")==1 and repos["repositories"][0]["full_name"]==c.PILOT_REPO,"wrong app scope")
    result=app.call("PUT",f"/repos/{c.PILOT_REPO}/pulls/{n}/merge",
                    {"sha":pr["head"]["sha"],"merge_method":"squash"})
    c.require(result.get("merged") is True and c.SHA.fullmatch(result.get("sha","")),"merge refused")
    print("PILOT_MERGED",result["sha"],"base_run",base_run)

if __name__=="__main__":
    main()
