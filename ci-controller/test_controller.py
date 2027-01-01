import unittest
import copy
import json
import controller as c

class Policy(unittest.TestCase):
    def setUp(self):
        self.pr = {"state":"open","draft":False,"number":2,
            "head":{"sha":"a"*40,"ref":"fix","repo":{"full_name":c.PILOT_REPO}},
            "base":{"sha":"b"*40,"ref":c.PILOT_BASE,"repo":{"full_name":c.PILOT_REPO}}}
        self.run = {"id":1,"event":"pull_request","status":"completed","path":c.PILOT_WORKFLOW,
            "head_sha":"a"*40,"conclusion":"failure","pull_requests":[{"number":2,
            "head":{"sha":"a"*40},"base":{"sha":"b"*40}}]}
        self.jobs = [{"name":"ci / plan","conclusion":"success"},
            {"name":"ci / heavy","conclusion":"failure","steps":[{"name":"Validate and build","conclusion":"failure"}]},
            {"name":"ci / ci-ok","conclusion":"failure"}]
        self.ledger = {"version":1,"attempts":[]}
        self.paths = ["sum.mjs"]
    def decision(self):
        return c.decide(self.pr,self.run,self.jobs,self.paths,self.ledger)
    def test_candidate(self):
        self.assertEqual(self.decision()["action"],"preflight")
    def test_closed(self):
        self.pr["state"]="closed"
        self.assertEqual(self.decision()["reason"],"closed-or-draft")
    def test_stale(self):
        self.run["head_sha"]="c"*40
        self.assertEqual(self.decision()["reason"],"stale-head")
    def test_base_changed(self):
        self.pr["base"]["sha"]="c"*40
        self.assertEqual(self.decision()["reason"],"unverified-base-or-pr")
    def test_wrong_workflow(self):
        self.run["path"]="other.yml"
        self.assertEqual(self.decision()["reason"],"untrusted-run")
    def test_green(self):
        self.run["conclusion"]="success"
        self.assertEqual(self.decision()["reason"],"green")
    def test_cancelled(self):
        self.run["conclusion"]="cancelled"
        self.assertEqual(self.decision()["action"],"defer")
    def test_contract(self):
        self.jobs[0]["conclusion"]="failure"
        self.assertEqual(self.decision()["reason"],"contract-or-plan-failure")
    def test_forbidden(self):
        self.paths.append(".github/workflows/ci.yml")
        self.assertEqual(self.decision()["reason"],"outside-source-allowlist")
    def test_missing(self):
        self.jobs.pop()
        self.assertEqual(self.decision()["reason"],"missing-job")
    def test_infrastructure(self):
        with self.assertRaises(ValueError):
            c.reserve(self.decision(),self.ledger,"d"*64,"infra")
        self.assertEqual(self.ledger["attempts"],[])
    def test_duplicate_and_escalation(self):
        record=c.reserve(self.decision(),self.ledger,"d"*64,"deterministic-failure")
        self.assertEqual(record["alias"],"AI-CI-Fix")
        self.assertEqual(self.decision()["reason"],"duplicate-event")
        c.complete(self.ledger,record["key"],"proposed","f"*64)
        self.run["id"]=2
        second=c.reserve(self.decision(),self.ledger,"d"*64,"deterministic-failure")
        self.assertEqual(second["alias"],"AI-CI-Complex")
        c.complete(self.ledger,second["key"],"rejected","f"*64)
        self.run["id"]=3
        with self.assertRaises(ValueError):
            c.reserve(self.decision(),self.ledger,"d"*64,"deterministic-failure")
        third=c.reserve(self.decision(),self.ledger,"e"*64,"deterministic-failure")
        c.complete(self.ledger,third["key"],"rejected","f"*64)
        self.run["id"]=4
        self.assertEqual(self.decision()["reason"],"budget-exhausted")
    def test_patch(self):
        record=c.reserve(self.decision(),self.ledger,"d"*64,"deterministic-failure")
        candidate={"files":{"sum.mjs":"export const sum=(a,b)=>a+b;"},"preflight":"failed","posttest":"passed"}
        c.complete(self.ledger,record["key"],"proposed",c.digest(json.dumps(candidate,sort_keys=True,separators=(",",":"))))
        result=c.validate_patch(self.pr,record,candidate)
        self.assertEqual(result["expectedHeadOid"],"a"*40)
        self.assertEqual(result["branch"]["branchName"],"fix")
        tampered=copy.deepcopy(candidate)
        tampered["files"]["sum.mjs"]="other"
        with self.assertRaises(ValueError):
            c.validate_patch(self.pr,record,tampered)
        self.pr["head"]["sha"]="c"*40
        with self.assertRaises(ValueError):
            c.validate_patch(self.pr,record,candidate)
    def test_publish_refusal(self):
        record=c.reserve(self.decision(),self.ledger,"d"*64,"deterministic-failure")
        candidate={"files":{"sum.mjs":"export const sum=(a,b)=>a+b;"},"preflight":"failed","posttest":"passed"}
        c.complete(self.ledger,record["key"],"proposed",c.digest(json.dumps(candidate,sort_keys=True,separators=(",",":"))))
        class Fake:
            def call(self, method, path, body):
                return {"errors":[{"message":"stale head"}]}
        with self.assertRaises(ValueError):
            c.publish(Fake(),self.pr,record,candidate)

if __name__ == "__main__":
    unittest.main()

