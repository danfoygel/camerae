#!/usr/bin/env python3
"""Tests for what keeps a failed feed from emptying the catalog: python3 tools/test_catalog.py"""

import io
import json
import os
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from unittest import mock

import build_catalog
import check_catalog


def cam(cid, source="caltrans"):
    return {"id": cid, "source": source}


def feed(*indexes):
    """A district's status feed with a working camera for each index."""
    return {"data": [{"cctv": {
        "index": str(i), "inService": "true",
        "location": {"latitude": "38.0", "longitude": "-121.0"},
        "imageData": {"static": {"currentImageURL": f"https://example.com/{i}.jpg"}},
    }} for i in indexes]}


class DistrictFallback(unittest.TestCase):
    PUBLISHED = [cam("ca-d1-7"), cam("ca-d4-8"), cam("ca-d4-9"), cam("ca-d12-3")]

    def fetch(self, districts, published=PUBLISHED):
        """Caltrans with these districts' feeds; a value that's an exception is raised."""
        def fetch_json(url):
            answer = districts[int(url.split("/data/d")[1].split("/")[0])]
            if isinstance(answer, Exception):
                raise answer
            return answer

        with mock.patch.multiple(build_catalog, fetch_json=fetch_json, POLITE_DELAY_S=0,
                                 CALTRANS_DISTRICTS=list(districts)), \
                redirect_stderr(io.StringIO()) as log, redirect_stdout(io.StringIO()):
            cameras = build_catalog.fetch_source("caltrans", {"caltrans": published})
        return [c["id"] for c in cameras], log.getvalue()

    def test_a_failed_district_keeps_its_published_cameras(self):
        for failure in (TimeoutError("timed out"), {"error": "not a feed"}, feed()):
            with self.subTest(failure=failure):
                ids, log = self.fetch({1: feed(1), 4: failure})
                self.assertEqual(ids, ["ca-d1-1", "ca-d4-8", "ca-d4-9"])
                self.assertIn("caltrans D04", log)
                self.assertIn("keeping its 2 cameras", log)

    def test_district_1_does_not_take_district_12s_cameras(self):
        ids, _ = self.fetch({1: TimeoutError(), 12: feed(5)})
        self.assertEqual(ids, ["ca-d1-7", "ca-d12-5"])

    def test_every_district_failing_keeps_all_published_cameras(self):
        ids, _ = self.fetch({d: TimeoutError() for d in (1, 4, 12)})
        self.assertEqual(ids, [c["id"] for c in self.PUBLISHED])

    def test_a_failed_district_with_nothing_published_is_skipped(self):
        ids, log = self.fetch({1: feed(1), 4: TimeoutError()}, published=[])
        self.assertEqual(ids, ["ca-d1-1"])
        self.assertIn("no published cameras", log)


class Guard(unittest.TestCase):
    def check(self, new, published):
        """check_catalog.py's exit message, or None when it lets the publish through.
        What it printed is left in self.log."""
        with tempfile.TemporaryDirectory() as folder:
            paths = []
            for name, cameras in (("new", new), ("published", published)):
                paths.append(os.path.join(folder, f"{name}.json"))
                with open(paths[-1], "w") as f:
                    json.dump({"cameras": cameras}, f)
            with mock.patch("sys.argv", ["check_catalog.py", *paths]), \
                    redirect_stderr(io.StringIO()) as log, redirect_stdout(io.StringIO()):
                self.log = log.getvalue
                try:
                    check_catalog.main()
                except SystemExit as exit:
                    return exit.code
        return None

    def lose(self, lost, of):
        """The check's answer when a district of this many cameras, small beside another, loses some."""
        big = [cam(f"ca-d4-{i}") for i in range(900)]
        district = [cam(f"ca-d1-{i}") for i in range(of)]
        return self.check(big + district[lost:], big + district)

    def test_a_district_drop_only_warns(self):
        for lost, of in ((5, 21), (10, 10), (11, 40), (21, 100), (40, 40)):
            with self.subTest(lost=lost, of=of):
                self.assertIsNone(self.lose(lost, of))
                self.assertIn(f"caltrans D1 dropped from {of} to {of - lost} cameras", self.log())

    def test_a_district_within_the_share_passes_without_a_warning(self):
        self.assertIsNone(self.lose(20, 100))
        self.assertNotIn("dropped", self.log())

    def test_a_caltrans_wide_drop_still_stops_the_publish(self):
        published = [cam(f"ca-d{d}-{i}") for d in (1, 4) for i in range(50)]
        self.assertIsNotNone(self.check(published[21:], published))
        self.assertIn("caltrans cameras 100 -> 79  (too few)", self.log())

    def test_a_lost_source_still_stops_the_publish(self):
        published = [cam("ca-d4-1"), cam("nv-1", "nevada")]
        self.assertIsNotNone(self.check(published[:1], published))


if __name__ == "__main__":
    unittest.main()
