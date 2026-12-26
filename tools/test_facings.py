#!/usr/bin/env python3
"""Tests for the facing record and how it reaches the catalog: python3 tools/test_facings.py"""

import json
import os
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from unittest import mock

import build_catalog
import camera_facing
import camera_side
import update_facings


NOON = datetime(2027, 2, 1, 20, tzinfo=timezone.utc)  # Pacific


def cam(cid="a", lat=38.0, lon=-121.0, **extra):
    return {"id": cid, "source": "caltrans", "name": "", "road": "I-5", "lat": lat, "lon": lon, **extra}


def entry(*bearings, **extra):
    e = {"lat": 38.0, "lon": -121.0, "side": {"status": "clear", "bearing": 0}, **extra}
    for n, bearing in enumerate(bearings, 1):
        update_facings.record(e, f"2027-01-{n:02}", bearing)
    return e


class Settling(unittest.TestCase):
    def test_needs_three_agreeing_days(self):
        self.assertNotIn("facing", entry(10, 10))
        self.assertEqual(entry(10, 10, 10)["facing"], 10)

    def test_days_without_an_answer_do_not_count(self):
        self.assertNotIn("facing", entry(10, None, 10, None))
        self.assertEqual(entry(10, None, 10, None, 10)["facing"], 10)

    def test_a_turned_camera_loses_its_facing_until_answers_agree_again(self):
        self.assertNotIn("facing", entry(10, 10, 10, 190))
        self.assertNotIn("facing", entry(10, 10, 10, 190, 190, 190, 190))
        self.assertEqual(entry(10, 10, 10, 190, 190, 190, 190, 190)["facing"], 190)


class Record(unittest.TestCase):
    def test_moved_and_gone_cameras_restart(self):
        facings = {"a": entry(10, 10, 10), "gone": entry(10)}
        update_facings.sync(facings, [cam(lat=38.1)])
        self.assertEqual(facings, {"a": {"lat": 38.1, "lon": -121.0, "side": {"status": "not looked up"}}})

    def test_partway_cameras_go_first_and_none_twice_a_day(self):
        cams = [cam(c) for c in ("done", "new", "partway", "today")]
        facings = {"done": entry(10, 10, 10), "new": entry(), "partway": entry(10),
                   "today": entry(checked="2027-02-01")}
        self.assertEqual([c["id"] for c in update_facings.choose(facings, cams, NOON, 9)],
                         ["partway", "new", "done"])

    def test_runs_on_one_day_share_the_daily_count(self):
        cams = [cam(c) for c in ("a", "b", "c", "d")]
        facings = {"a": entry(checked="2027-02-01"), "b": entry(checked="2027-02-01"), "c": entry(), "d": entry()}
        self.assertEqual(len(update_facings.choose(facings, cams, NOON, 3)), 1)
        self.assertEqual(update_facings.choose(facings, cams, NOON, 2), [])
        self.assertEqual(update_facings.choose(facings, cams, NOON, 1), [])

    def test_only_sunlit_cameras_are_chosen(self):
        cams = [cam("california"), cam("illinois", lat=41.9, lon=-87.6)]
        facings = {"california": entry(), "illinois": entry()}
        def chosen(hour):
            now = NOON.replace(hour=hour)
            return [c["id"] for c in update_facings.choose(facings, cams, now, 9)]
        self.assertEqual(chosen(15), ["illinois"])          # 9 AM Central, 7 AM Pacific
        self.assertEqual(chosen(20), ["california", "illinois"])
        self.assertEqual(chosen(23), ["california"])        # 5 PM Central, 3 PM Pacific
        self.assertEqual(chosen(6), [])

    def test_a_california_afternoon_is_one_day(self):
        self.assertEqual(update_facings.local_day(datetime(2027, 6, 1, 23, 30, tzinfo=timezone.utc)), "2027-06-01")
        self.assertEqual(update_facings.local_day(datetime(2027, 6, 2, 1, 0, tzinfo=timezone.utc)), "2027-06-01")


class Looking(unittest.TestCase):
    def look(self, ask):
        cams = [cam(c) for c in ("a", "b")]
        facings = {"a": entry(), "b": entry()}
        with tempfile.TemporaryDirectory() as folder, \
                mock.patch("camera_facing.snapshot", return_value=("image/jpeg", "")), \
                mock.patch("camera_facing.ask", side_effect=lambda batch, model: ask(path)):
            path = os.path.join(folder, "facings.json")
            result = update_facings.look(facings, cams, update_facings.local_day(NOON), "model", path)
        return cams, facings, result

    def test_failed_calls_count_today_and_keep_their_place_tomorrow(self):
        def fail(path):
            raise RuntimeError("no answer")
        cams, facings, result = self.look(fail)
        self.assertEqual(result, (0, 1))
        self.assertEqual(update_facings.choose(facings, cams, NOON, 9), [])
        self.assertNotIn("checked", facings["a"])
        self.assertEqual(len(update_facings.choose(facings, cams, NOON + timedelta(days=1), 9)), 2)

    def test_cameras_missing_from_an_answer_count_today(self):
        cams, facings, _ = self.look(lambda path: ({"a": Facing.VIEW}, 0))
        self.assertEqual(facings["a"]["answers"], [["2027-02-01", 0]])
        self.assertEqual(update_facings.choose(facings, cams, NOON, 9), [])

    def test_cameras_are_saved_as_tried_before_the_call(self):
        saved = []
        def ask(path):
            with open(path) as f:
                saved.append(json.load(f))
            return {}, 0
        self.look(ask)
        self.assertEqual([e["tried"] for e in saved[0].values()], ["2027-02-01", "2027-02-01"])


class Facing(unittest.TestCase):
    VIEW = {"view": "along", "near_lanes": "right", "near_traffic": "away", "confidence": "high",
            "printed_carriageway": "none"}

    def test_lanes_decide_the_facing(self):
        side = {"bearing": 100}
        self.assertEqual(camera_facing.facing(side, self.VIEW)[0], 100)
        self.assertEqual(camera_facing.facing(side, {**self.VIEW, "near_lanes": "left", "near_traffic": "toward"})[0], 280)
        self.assertIsNone(camera_facing.facing(side, {**self.VIEW, "near_traffic": "toward"})[0])

    def test_text_on_the_picture_can_overrule_the_map(self):
        self.assertIsNone(camera_facing.facing({"bearing": 10}, {**self.VIEW, "printed_carriageway": "S"})[0])

    def test_right_of_a_northbound_line_is_the_northbound_side(self):
        way = {"tags": {"ref": "I 5"}, "geometry": [{"lat": 37.999, "lon": -121.00015}, {"lat": 38.001, "lon": -121.00015}]}
        side = camera_side.find_side(cam(lat=38.00001, lon=-121.00001), [way])
        self.assertEqual((side["status"], side["bearing"]), ("clear", 0))


class Catalog(unittest.TestCase):
    def test_only_settled_facings_at_the_same_spot_are_published(self):
        cams = [cam("settled"), cam("partway", facing=5), cam("moved", lat=39.0), cam("unknown")]
        build_catalog.add_facings(cams, {"settled": entry(10, 10, 10), "partway": entry(10), "moved": entry(10, 10, 10)})
        self.assertEqual([c.get("facing") for c in cams], [10, None, None, None])
        self.assertNotIn("facing", cams[1])


if __name__ == "__main__":
    unittest.main()
