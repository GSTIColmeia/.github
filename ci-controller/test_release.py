import unittest,tempfile,pathlib,hashlib
import review,release
import test_controller

class Merge(unittest.TestCase):
    def test_policy(self):
        p=test_controller.Policy();p.setUp()
        p.pr["mergeable"]=True
        p.run["conclusion"]="success"
        for j in p.jobs:j["conclusion"]="success"
        p.jobs.append({"name":"ci / integration","conclusion":"success"})
        f=lambda **kw:review.merge_policy(p.pr,p.run,p.jobs,p.paths,p.ledger,**kw)
        self.assertEqual(f(),"main-not-verified")
        self.assertEqual(f(main_healthy=True),"eligible")
        self.assertEqual(f(main_healthy=True,confirmed_bug=True),"confirmed-bug")
        p.paths.append(".github/workflows/ci.yml")
        self.assertEqual(f(main_healthy=True),"high-risk-or-empty")
        p.paths.pop()
        p.jobs[0]["conclusion"]="skipped"
        self.assertEqual(f(main_healthy=True),"missing-or-failed-required-job")

class Release(unittest.TestCase):
    def test_versioned_delivery(self):
        with tempfile.TemporaryDirectory() as d:
            a=b"export const sum = (a,b)=>a+b;"
            b=b"export const sum = (x,y)=>x+y;"
            f=lambda seq,s,artifact,health=True:release.deliver(d,seq,s,artifact,release.sha256(artifact),lambda p:health and p.read_bytes()==artifact)
            self.assertEqual(f(1,"a",a),"deployed")
            self.assertEqual(f(1,"a",a),"already-deployed")
            self.assertEqual(f(2,"b",b,False),"rolled-back")
            self.assertEqual((pathlib.Path(d)/"app.js").read_bytes(),a)
            self.assertEqual(f(2,"b",b),"deployed")
            with self.assertRaises(ValueError):f(1,"a",a)
            with self.assertRaises(ValueError):release.deliver(d,3,"c",b,"wrong",lambda p:True)


