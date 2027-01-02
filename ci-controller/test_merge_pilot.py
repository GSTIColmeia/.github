import unittest
from unittest.mock import patch
import merge_pilot

class MergeProof(unittest.TestCase):
    def test_base_no_runs(self):
        class Api:
            def pages(self, path, key):
                return []
        self.assertIsNone(merge_pilot.choose_base_run(Api(),"a"*40))
    def test_skips_unhealthy_base(self):
        class Api:
            def pages(self, path, key):
                return [{"id":1},{"id":2}]
        with patch.object(merge_pilot,"base_healthy",side_effect=[False,True]):
            self.assertEqual(merge_pilot.choose_base_run(Api(),"a"*40),2)
    def test_missing_base_is_not_eligible(self):
        self.assertEqual(merge_pilot.merge_policy({}, {}, [], [], {"attempts":[]}),"main-not-verified")

    def test_trusted_review_marker_and_sha(self):
        import json
        marker="<!-- colmeia-ci-review-v1 -->"
        comment={"user":{"login":"github-actions[bot]","type":"Bot"},
                 "body":marker+"\n"+json.dumps({"head":"a","status":"reviewed","findings":[]})}
        self.assertTrue(merge_pilot.clean_review([comment],"a"))
        self.assertFalse(merge_pilot.clean_review([comment],"b"))
        self.assertFalse(merge_pilot.clean_review([comment,comment],"a"))
        comment["user"]["type"]="User"
        self.assertFalse(merge_pilot.clean_review([comment],"a"))
