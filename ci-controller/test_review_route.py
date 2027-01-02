import unittest
from review import review_route

class ReviewRouteTest(unittest.TestCase):
    def test_human(self):
        self.assertEqual(review_route({"attempts":[]},"x"),("AI-CI-Review","human-or-unknown"))
    def test_unknown_correction_is_not_claimed_independent(self):
        x={"status":"published","published_sha":"x"}
        self.assertEqual(review_route({"attempts":[x]},"x"),("AI-CI-Review","not-confirmed"))
    def test_known_corrector(self):
        for model,alias in [("gpt-6.2-sol","AI-CI-Review-Sol"),("claude-opus-5-6","AI-CI-Review-Opus"),("gpt-6.3-astra","AI-CI-Review-Astra")]:
            x={"status":"published","published_sha":"x","effective_model":model}
            self.assertEqual(review_route({"attempts":[x]},"x"),(alias,"requested-cross-review"))
    def test_mismatched_commit(self):
        x={"status":"published","published_sha":"y","effective_model":"gpt-6.2-sol"}
        self.assertEqual(review_route({"attempts":[x]},"x"),("AI-CI-Review","human-or-unknown"))
