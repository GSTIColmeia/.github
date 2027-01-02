import unittest
from recovery import reconcile

class RecoveryTest(unittest.TestCase):
    def setUp(self):
        self.pr={"state":"open","head":{"sha":"a"},"base":{"sha":"b"}}
        self.a={"status":"reserved","head":"a","base":"b","orchestrator_run_id":9}
    def test_running_never_released(self):
        self.assertEqual(reconcile(self.a,self.pr,{"id":9,"status":"in_progress"}),"wait")
    def test_completed_marked_interrupted(self):
        self.assertEqual(reconcile(self.a,self.pr,{"id":9,"status":"completed"}),"interrupted")
    def test_old_records_require_investigation(self):
        del self.a["orchestrator_run_id"]
        self.assertEqual(reconcile(self.a,self.pr,None),"needs-investigation")
    def test_stale_base(self):
        self.pr["base"]["sha"]="changed"
        self.assertEqual(reconcile(self.a,self.pr,None),"obsolete")
    def test_proposal_recovery(self):
        self.a["status"]="proposed"
        self.assertEqual(reconcile(self.a,self.pr,None),"resume-publish")
        self.pr["head"]["sha"]="different"
        self.assertEqual(reconcile(self.a,self.pr,None),"verify-commit-before-reconcile")
