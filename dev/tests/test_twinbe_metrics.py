"""Synthetic windows only. These tests do not measure the product."""
import contextlib
import csv
import hashlib
import io
import json
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
import twinbe_metrics as metrics


class TimingTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.csv = Path(temp.name) / "capture.csv"
        self.out = Path(temp.name) / "evidence"

    def capture(self, rows):
        with self.csv.open("w", encoding="utf-8-sig", newline="") as stream:
            writer = csv.writer(stream)
            writer.writerow(["seq", "acquired_ns", "kind"])
            writer.writerows(rows)

    def cli(self, slots, expected):
        args = [str(self.csv), "--period-ns", "1000", "--slots", str(slots),
                "--start-ns", "100", "--output", str(self.out)]
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(metrics.main(args), expected)
        if expected != 2:
            result = json.loads((self.out / "summary.json").read_text(encoding="utf-8"))
            self.assertEqual(result["numeric_pass"], expected == 0)
            self.assertEqual(result["source_sha256"], hashlib.sha256(self.csv.read_bytes()).hexdigest())
            return result

    def rows(self):
        with (self.out / "slots.csv").open(encoding="utf-8", newline="") as stream:
            return list(csv.DictReader(stream))

    def test_thresholds_inclusive_and_preserve_evidence(self):
        self.capture([(0, 140, "real"), (1, 1150, "real"), (2, 2140, "real")])
        summary = self.cli(3, 0)
        self.assertEqual(summary["mean_period_ns"], 1000)
        self.assertEqual(summary["min_period_ns"], 990)
        self.assertEqual(summary["maxima"]["max_period"], {"seq": 1, "ns": 1010})
        self.assertEqual(summary["maxima"]["max_positive_delay"], {"seq": 1, "ns": 50})
        self.assertEqual(summary["p999_abs_jitter_ns"], 10)
        self.capture([])
        self.cli(3, 2)
        self.assertEqual(self.rows()[1]["acquired_ns"], "1150")

    def test_missing_at_edges_and_middle_interpolation_never_fills(self):
        self.capture([(1, 1100, "real"), (2, "", "interpolated"), (3, 3101, "real"),
                      (4, 4100, "interpolated"), (4, 4102, "real")])
        result = self.cli(6, 1)
        self.assertEqual(result["missing_rate"], 0.5)
        self.assertEqual(result["interpolated"], 2)
        self.assertEqual(result["adjacent_pairs"], 1)
        self.assertEqual(result["mean_period_ns"], 1001)
        self.assertEqual(result["maxima"]["max_gap_across_loss"], {"seq": 3, "ns": 2001})
        rows = self.rows()
        self.assertEqual([r["seq"] for r in rows if r["status"] == "missing"], ["0", "2", "5"])
        self.assertEqual(rows[3]["period_ns"], "")
        self.assertEqual(rows[3]["gap_ns"], "2001")

    def test_duplicate_and_reordering_do_not_improve_result(self):
        self.capture([(1, 1151, "real"), (0, 100, "real"), (1, 1100, "real")])
        result = self.cli(2, 1)
        self.assertEqual((result["duplicates"], result["reordered"]), (1, 1))
        self.assertFalse(result["checks"]["max_positive_delay"])
        self.assertFalse(result["checks"]["max_abs_jitter"])
        self.assertEqual(self.rows()[1]["acquired_ns"], "1151")

    def test_bad_clock_and_early_release(self):
        self.capture([(0, 100, "real"), (1, 100, "real"), (2, 99, "real")])
        result = self.cli(3, 1)
        self.assertEqual(result["non_increasing_clock"], 2)
        self.assertEqual(result["early"], 2)
        self.assertIsNone(result["mean_period_ns"])
        self.assertIsNone(result["p999_abs_jitter_ns"])

    def test_no_samples(self):
        self.capture([])
        result = self.cli(3, 1)
        self.assertEqual(result["missing"], 3)
        self.assertIsNone(result["maxima"]["max_positive_delay"])

    def test_nearest_rank_ignores_one_of_a_thousand_but_max_retains_it(self):
        self.capture((i, 100 + i * 1000 + (50 if i == 1000 else 0), "real") for i in range(1001))
        summary = self.cli(1001, 0)
        self.assertEqual(summary["maxima"]["max_abs_jitter"], {"seq": 1000, "ns": 50})
        self.assertEqual(summary["p999_abs_jitter_ns"], 0)

    def test_drift_fails_mean_only(self):
        self.capture([(0, 100, "real"), (1, 1102, "real"), (2, 2103, "real")])
        summary = self.cli(3, 1)
        self.assertEqual([k for k, v in summary["checks"].items() if not v], ["mean_period"])

    def test_reject_invalid_window_and_input_without_creating_evidence(self):
        self.capture([])
        self.cli(1, 2)
        for row in [(0, "", "real"), (-1, 1, "real"), (3, 1, "real"),
                    (1, 1, "unknown"), (1, 1.5, "real"), (0, 1, "real", "extra")]:
            with self.subTest(row=row):
                self.capture([row])
                self.cli(3, 2)
                self.assertFalse(self.out.exists())


if __name__ == "__main__":
    unittest.main()
