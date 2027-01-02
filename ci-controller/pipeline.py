"""Live pilot orchestration; only the tiny disposable fixture is accepted."""
import os, json, base64, re
import controller as c

def output(**values):
    with open(os.environ["GITHUB_OUTPUT"],"a",encoding="utf-8") as f:
        for k,v in values.items():
            assert "\n" not in str(v)
            f.write(f"{k}={v}\n")

def data(api,path,ref):
    r=api.call("GET",f"/repos/{c.PILOT_REPO}/contents/{path}?ref={ref}")
    c.require(r.get("encoding")=="base64","unexpected content encoding")
    return base64.b64decode(r["content"]).decode("utf-8")

def fixture(api,pr):
    head,base=pr["head"]["sha"],pr["base"]["sha"]
    source=data(api,"sum.mjs",head)
    test=data(api,"sum.test.mjs",base)
    # Never execute arbitrary PR code in this disposable proof.
    c.require(source=="export const sum = (a,b) => a-b;\n","unexpected pilot source")
    c.require(test=="import assert from 'node:assert/strict';\nimport {test} from 'node:test';\nimport {sum} from './sum.mjs';\ntest('sum',()=>assert.equal(sum(2,3),5));\n","unexpected pilot test")
    return source,test

def b64(s):
    return base64.b64encode(s.encode()).decode()

def main():
    c.require(os.environ["GITHUB_REPOSITORY"]==c.PILOT_REPO,"outside pilot")
    mode=os.environ["MODE"]
    api=c.GitHub(os.environ["GH_TOKEN"])
    n=int(os.environ["PR_NUMBER"]); run_id=int(os.environ["RUN_ID"])
    pr,run,jobs,paths,ledger,comment=c.inspect(api,n,run_id)
    decision=c.decide(pr,run,jobs,paths,ledger)
    print(json.dumps(decision,sort_keys=True))
    if mode=="inspect":
        if decision["action"]!="preflight":
            output(eligible="false"); return
        src,test=fixture(api,pr)
        output(eligible="true",head=decision["head"],base=decision["base"],source=b64(src),test=b64(test),
               signature=c.digest(src+test))
    elif mode=="reserve":
        c.require(decision["action"]=="preflight","not eligible")
        src,test=fixture(api,pr)
        c.require(os.environ["HEAD"]==decision["head"] and os.environ["BASE"]==decision["base"],"stale preflight")
        signature=c.digest(src+test)
        c.require(os.environ["SIGNATURE"]==signature and os.environ["REPRODUCED"]=="true","missing reproduction")
        record=c.reserve(decision,ledger,signature,"deterministic-failure")
        record["orchestrator_run_id"]=int(os.environ["GITHUB_RUN_ID"])
        c.save_ledger(api,n,ledger,comment)
        output(alias=record["alias"],key=record["key"])
    elif mode=="finish":
        key=os.environ["KEY"]
        rec=next((x for x in ledger["attempts"] if x["key"]==key),None)
        c.require(rec is not None and rec["status"]=="reserved","missing reservation")
        if (pr["head"]["sha"]!=rec["head"] or pr["base"]["sha"]!=rec["base"] or pr["state"]!="open"):
            c.complete(ledger,key,"infra"); c.save_ledger(api,n,ledger,comment)
            output(result="obsolete"); return
        if os.environ["AGENT_OUTCOME"]!="proposed":
            c.complete(ledger,key,"unavailable"); c.save_ledger(api,n,ledger,comment)
            output(result="unavailable"); return
        source=base64.b64decode(os.environ["CANDIDATE"],validate=True).decode()
        # Independent fixture-specific semantic check, not an AI verdict.
        c.require(re.fullmatch(r"\s*export\s+const\s+sum\s*=\s*\(\s*a\s*,\s*b\s*\)\s*=>\s*a\s*\+\s*b\s*;?\s*",source) is not None,"candidate does not implement addition")
        candidate={"files":{"sum.mjs":source},"preflight":"failed","posttest":"passed"}
        h=c.digest(json.dumps(candidate,sort_keys=True,separators=(",",":")))
        c.complete(ledger,key,"proposed",h)
        c.validate_patch(pr,rec,candidate)
        rec["candidate"]=candidate # bounded pilot content; durable for later publisher
        c.save_ledger(api,n,ledger,comment)
        output(result="validated-proposal",digest=h,candidate=b64(source))
        print("Validated proposal; publication requires dedicated App token.")
    elif mode=="publish":
        key=os.environ["KEY"]
        rec=next((x for x in ledger["attempts"] if x["key"]==key),None)
        c.require(rec is not None and rec["status"]=="proposed","no validated proposal")
        token=os.environ.get("APP_TOKEN","")
        c.require(bool(token) and token!=os.environ["GH_TOKEN"],"dedicated App token required")
        app=c.GitHub(token)
        installed=app.call("GET","/installation/repositories?per_page=100")
        c.require(installed.get("total_count")==1 and installed["repositories"][0]["full_name"]==c.PILOT_REPO,
                  "pilot App must be scoped to ci-poc only")
        candidate=rec.get("candidate")
        if candidate is None: # Earlier pilot record contains digest only; provided fixture bytes must match it.
            candidate={"files":{"sum.mjs":base64.b64decode(os.environ["CANDIDATE"],validate=True).decode()},
                       "preflight":"failed","posttest":"passed"}
        oid=c.publish(app,pr,rec,candidate)
        rec["status"]="published"
        rec["published_sha"]=oid
        c.save_ledger(api,n,ledger,comment)
        output(result="published",head=oid)
        print("PUBLISHED_SHA",oid)
    else: raise ValueError("unknown mode")

if __name__=="__main__":
    main()

