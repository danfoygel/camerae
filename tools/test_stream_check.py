#!/usr/bin/env python3
"""Tests for dropping dead streams and the guard on live video: python3 tools/test_stream_check.py"""

import io
import json
import os
import tempfile
import unittest
import urllib.error
from contextlib import redirect_stderr
from unittest import mock

import build_catalog
import check_catalog


def cam(url, source="caltrans"):
    return {"source": source, "hlsURL": url}


class StreamCheck(unittest.TestCase):
    def run_check(self, health, answers, **options):
        """One run over a camera per stream in `answers`: the streams still live, and the order probed."""
        cameras, order = [cam(url) for url in answers], []

        def probe(url):
            order.append(url)
            return answers[url]

        with mock.patch.object(build_catalog, "probe", probe), \
                mock.patch.object(build_catalog, "STREAM_CHECK_WORKERS", 1), redirect_stderr(io.StringIO()):
            build_catalog.drop_dead_streams(cameras, health, **options)
        return [c["hlsURL"] for c in cameras if c["hlsURL"]], order

    def runs(self, *results, health=None):
        """Whether stream "a" is live after each of these runs."""
        health = {} if health is None else health
        return [self.run_check(health, {"a": result})[0] == ["a"] for result in results]

    def test_only_a_second_dead_run_drops_a_stream(self):
        self.assertEqual(self.runs("dead", "dead"), [True, False])

    def test_a_200_starts_the_count_over(self):
        self.assertEqual(self.runs("dead", "live", "dead", "dead"), [True, True, True, False])
        self.assertEqual(self.runs("dead", "dead", "live", "dead"), [True, False, True, True])

    def test_an_unsettled_answer_changes_nothing(self):
        self.assertEqual(self.runs(None, None, None), [True, True, True])
        self.assertEqual(self.runs("dead", None, "dead", None), [True, True, False, False])

    def test_entries_from_before_the_count(self):
        def old(dead):
            return {"a": {"checked": "2026-12-01", "dead": dead}}
        self.assertEqual(self.runs("dead", "dead", health=old(False)), [True, False])
        self.assertEqual(self.runs("dead", health=old(True)), [False])
        self.assertEqual(self.runs("live", "dead", health=old(True)), [True, True])

    def test_streams_found_dead_once_go_first(self):
        health = {"old": {"checked": "2026-12-01", "dead": False},
                  "dropped": {"checked": "2026-12-02", "dead": True, "deadRuns": 2},
                  "recent": {"checked": "2026-12-03", "dead": False, "deadRuns": 0},
                  "once": {"checked": "2026-12-04", "dead": False, "deadRuns": 1}}
        _, order = self.run_check(health, dict.fromkeys(["recent", "new", "dropped", "once", "old"], "live"))
        self.assertEqual(order, ["once", "new", "old", "dropped", "recent"])

    def test_streams_past_the_time_budget_keep_their_result(self):
        health = {"a": {"checked": "2026-12-01", "dead": False, "deadRuns": 1}}
        before = json.loads(json.dumps(health))
        with mock.patch("time.monotonic", side_effect=[0, 61, 61]):
            live, order = self.run_check(health, {"a": "dead", "new": "dead"}, minutes=1)
        self.assertEqual((live, order, health), (["a", "new"], [], before))

    def test_one_dead_run_is_enough_without_a_record(self):
        self.assertEqual(self.run_check({}, {"a": "dead"}, dead_runs=1)[0], [])


class Probe(unittest.TestCase):
    def probe(self, *answers):
        """What a stream counts as when its host gives these answers in turn."""
        answers = [urllib.error.HTTPError("", a, "", {}, None) if isinstance(a, int) else a for a in answers]
        with mock.patch("urllib.request.urlopen", side_effect=answers):
            return build_catalog.probe("https://example.com/a.m3u8")

    def test_only_a_confirmed_404_or_410_is_dead(self):
        ok = mock.MagicMock()
        self.assertEqual(self.probe(ok), "live")
        self.assertEqual(self.probe(TimeoutError(), ok), "live")
        self.assertEqual(self.probe(404, 404), "dead")
        self.assertEqual(self.probe(TimeoutError(), 410), "dead")
        self.assertIsNone(self.probe(404, 403))
        self.assertIsNone(self.probe(404, TimeoutError()))


class LiveVideoGuard(unittest.TestCase):
    def check(self, new, published):
        """check_catalog.py's exit message, or None when it lets the publish through."""
        with tempfile.TemporaryDirectory() as folder:
            paths = []
            for name, cameras in (("new", new), ("published", published)):
                paths.append(os.path.join(folder, f"{name}.json"))
                with open(paths[-1], "w") as f:
                    json.dump({"cameras": [{"id": f"ca-d4-{n}", **c} for n, c in enumerate(cameras)]}, f)
            with mock.patch("sys.argv", ["check_catalog.py", *paths]), redirect_stderr(io.StringIO()):
                try:
                    check_catalog.main()
                except SystemExit as stop:
                    return stop.code
        return None

    def test_losing_a_sources_live_video_stops_the_publish(self):
        published = [cam("a")] * 10 + [cam(None)] * 10 + [cam("n", "nevada")] * 90
        def dropping(count):
            return [cam(None)] * count + published[count:]
        self.assertIsNone(self.check(dropping(2), published))
        self.assertIn("live video", self.check(dropping(3), published))

    def test_a_source_that_never_had_video_passes(self):
        published = [cam(None, "illinois")] * 5
        self.assertIsNone(self.check(published, published))

    def test_losing_cameras_still_stops_the_publish(self):
        self.assertIn("cameras", self.check([cam(None)] * 7, [cam(None)] * 10))


if __name__ == "__main__":
    unittest.main()
