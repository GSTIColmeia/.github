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
