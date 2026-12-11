#!/usr/bin/env python3
"""Replay nightly download failures without requiring repositories or an Android SDK."""

from __future__ import annotations

import contextlib
import io
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import nightly_fetch_dependencies as fetch


class NightlyFetchTest(unittest.TestCase):
    def setUp(self):
        self.output = io.StringIO()
        self.enterContext(contextlib.redirect_stdout(self.output))
        self.sleep = self.enterContext(patch.object(fetch.time, "sleep"))
        self.enterContext(patch.object(fetch.random, "uniform", return_value=17))
        self.run = self.enterContext(patch.object(fetch.subprocess, "run"))

    def replies(self, *outputs):
        self.run.side_effect = [subprocess.CompletedProcess([], code, text) for code, text in outputs]

    def test_throttled_cached_build_does_not_refresh(self):
        self.replies((1, "Received status code 429 from server: Too Many Requests"), (0, "built"))
        self.assertEqual(fetch.fetch_stage("build", ["./gradlew", "build"]), 0)
        self.assertEqual([call.args[0] for call in self.run.call_args_list], [["./gradlew", "build"]] * 2)
        self.sleep.assert_called_once_with(77)

    def test_missing_then_throttled_does_not_keep_refreshing(self):
        # Dec 8: a missing plugin is followed by 429s when refresh revalidates the cached buildSrc artifacts.
        self.replies((1, "Plugin [id: 'org.jetbrains.kotlin.android'] was not found"),
                     (1, "Could not HEAD 'https://repo.maven.apache.org/x'. Received status code 429"),
                     (0, "built"))
        self.assertEqual(fetch.fetch_stage("build", ["./gradlew", "build"]), 0)
        self.assertEqual([call.args[0] for call in self.run.call_args_list], [
            ["./gradlew", "build"], ["./gradlew", "build", "--refresh-dependencies"], ["./gradlew", "build"],
        ])
        self.assertEqual([call.args[0] for call in self.sleep.call_args_list], [77, 137])

    def test_missing_artifact_cache_is_refreshed(self):
        self.replies((1, "Could not find org.apache.httpcomponents:httpmime:4.5.6."), (0, "resolved"))
        self.assertEqual(fetch.fetch_stage("build", ["./gradlew"]), 0)
        self.assertIn("--refresh-dependencies", self.run.call_args_list[1].args[0])

    def test_successful_stages_are_not_restarted(self):
        self.replies((0, "Android resolved"),
                     (1, "Could not find org.jetbrains.kotlin:kotlin-stdlib:2.3.0."),
                     (0, "root resolved"), (0, "addon built"))
        self.assertEqual(fetch.main(), 0)
        commands = [call.args[0] for call in self.run.call_args_list]
        self.assertEqual(sum("android/godot-plugin" in c for c in commands), 1)
        self.assertNotIn("android/godot-plugin", commands[2])
        self.assertIn("--refresh-dependencies", commands[2])
        self.assertEqual(commands[3], ["./gradlew", "-q", "syncExampleAddonJar"])

    def test_persistent_download_failure_stays_red(self):
        self.replies(*[(1, "Received status code 429 from server")] * 3)
        self.assertEqual(fetch.fetch_stage("Android", ["./gradlew", "-p", "android/godot-plugin"]), 1)
        self.assertEqual(self.run.call_count, 3)
        self.assertTrue(all("android/godot-plugin" in c.args[0] for c in self.run.call_args_list))
        self.assertTrue(all("--refresh-dependencies" not in c.args[0] for c in self.run.call_args_list))

    def test_main_stops_on_the_failed_stage(self):
        with patch.object(fetch, "fetch_stage", return_value=2) as stage:
            self.assertEqual(fetch.main(), 2)
            self.assertEqual(stage.call_count, 1)

    def test_build_failure_is_not_retried_or_hidden(self):
        self.replies((1, "e: Unresolved reference: brokenRuntime"))
        self.assertEqual(fetch.main(), 1)
        self.assertEqual(self.run.call_count, 1)
        self.sleep.assert_not_called()

    def test_a_429_that_is_not_a_status_is_not_retried(self):
        self.replies((1, "e: file:///src/Main.kt:429:5 Unresolved reference: brokenRuntime"))
        self.assertEqual(fetch.main(), 1)
        self.assertEqual(self.run.call_count, 1)
        self.sleep.assert_not_called()

    def test_truncated_ndk_is_repaired_before_retry(self):
        with tempfile.TemporaryDirectory() as tmp:
            sdk = Path(tmp).resolve()
            ndk = sdk / "ndk/28.2.13676358"
            ndk.mkdir(parents=True)
            (ndk / "partial-download").touch()
            # Dec 1: the first invocation downloads, the second refuses the incomplete directory.
            self.replies((1, "An error occurred while preparing SDK package: Premature EOF"),
                         (1, f"[CXX1101] NDK at {ndk} did not have a source.properties file"),
                         (0, "installed and resolved"))
            with patch.dict(os.environ, {"ANDROID_HOME": str(sdk)}):
                self.assertEqual(fetch.fetch_stage("Android", ["./gradlew"]), 0)
            self.assertFalse(ndk.exists())
            self.assertTrue(all("--refresh-dependencies" not in c.args[0] for c in self.run.call_args_list))

    def test_ndk_repair_never_deletes_a_valid_install_or_another_path(self):
        with tempfile.TemporaryDirectory() as tmp:
            sdk = Path(tmp).resolve()
            valid = sdk / "ndk/28.2.13676358"
            valid.mkdir(parents=True)
            (valid / "source.properties").write_text("Pkg.Revision = 28.2.13676358")
            outside = sdk / "elsewhere/28.2.13676358"
            outside.mkdir(parents=True)
            linked = sdk / "ndk/29.0.1"
            linked.symlink_to(outside, target_is_directory=True)
            with patch.dict(os.environ, {"ANDROID_HOME": str(sdk)}):
                for ndk in (valid, outside, linked):
                    self.assertFalse(fetch.repair_ndk(f"NDK at {ndk} did not have a source.properties file"))
                    self.assertTrue(ndk.exists())


if __name__ == "__main__":
    unittest.main()
