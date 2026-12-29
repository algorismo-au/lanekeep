"""Pricing lookup: unlisted models, overrides, and trace-based estimates."""
import json
import shutil
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'ui'))
import server as srv  # noqa: E402

FULL = {'input_per_mtok': 1.0, 'output_per_mtok': 2.0,
        'cache_write_per_mtok': 1.0, 'cache_read_per_mtok': 1.0}


class TestUnlistedModel(unittest.TestCase):

    def test_unlisted_model_has_no_cost(self):
        self.assertEqual(srv._compute_cost('claude-example-9', 1000, 0, 0, 10), (None, None))

    def test_complete_override_prices_unlisted_model(self):
        cost, _ = srv._compute_cost('claude-example-9', 1_000_000, 0, 0, 1_000_000,
                                    pricing_overrides={'claude-example-9': FULL})
        self.assertEqual(cost, 3.0)

    def test_partial_override_leaves_it_unpriced(self):
        ovr = {'claude-example-9': {'input_per_mtok': 1.0}}
        self.assertEqual(srv._compute_cost('claude-example-9', 1000, 0, 0, 10,
                                           pricing_overrides=ovr), (None, None))


class TestPromptSizePricing(unittest.TestCase):

    def _cost(self, prompt, overrides=None):
        return srv._compute_cost('claude-haiku-5-5', prompt, 0, 0, 1_000_000,
                                 pricing_overrides=overrides)[0]

    def test_boundary_prompt_pays_lower_rate(self):
        self.assertEqual(self._cost(100_000), 0.51)

    def test_longer_prompt_pays_higher_rate(self):
        self.assertEqual(self._cost(200_000), 2.6)

    def test_override_wins_over_both_rates(self):
        ovr = {'claude-haiku-5-5': {'input_per_mtok': 1.0, 'output_per_mtok': 1.0}}
        self.assertEqual(self._cost(200_000, ovr), 1.2)


class TestPeakPrompt(unittest.TestCase):

    def test_earlier_long_prompt_keeps_higher_rate(self):
        cost, _ = srv._compute_cost('claude-haiku-5-5', 50_000, 0, 0, 1_000_000,
                                    peak_prompt_tokens=200_000)
        self.assertEqual(cost, 2.525)


class TestEstimates(unittest.TestCase):

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        (self.tmp / '.lanekeep' / 'traces').mkdir(parents=True)
        self.saved = srv.PROJECT_DIR, srv.CONFIG_PATH
        srv.PROJECT_DIR, srv.CONFIG_PATH = self.tmp, None
        srv._alltime_cache = {'key': None, 'data': None}
        (self.tmp / '.lanekeep' / 'traces' / 't.jsonl').write_text(json.dumps(
            {'event_type': 'PreToolUse', 'tool_name': 'Read', 'tool_input': {'a': 'b'}}) + '\n')

    def tearDown(self):
        srv.PROJECT_DIR, srv.CONFIG_PATH = self.saved
        shutil.rmtree(self.tmp, ignore_errors=True)

    def _entry(self, model):
        (self.tmp / '.lanekeep' / 'state.json').write_text(json.dumps({'model': model}))
        srv._alltime_cache = {'key': None, 'data': None}
        return srv._compute_alltime_from_traces(
            self.tmp / '.lanekeep' / 'traces')['top_cost_entries'][0]

    def test_estimate_flags_unlisted_model(self):
        self.assertTrue(self._entry('claude-example-9')['cost_unknown'])

    def test_estimate_for_listed_model_is_not_flagged(self):
        self.assertFalse(self._entry('claude-opus-5-6')['cost_unknown'])


if __name__ == '__main__':
    unittest.main()
