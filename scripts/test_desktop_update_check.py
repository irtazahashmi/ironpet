#!/usr/bin/env python3
"""Tests of the pure parts of scripts/desktop_update_check.py. Nothing here starts an app, a server or a real codesign.

  python3 -I scripts/test_desktop_update_check.py
"""
import argparse
import io
import os
import shutil
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import desktop_update_check as duc  # noqa: E402

CLEAN_FEED = """<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><title>IronPet</title>
<item><title>IronPet 1.2.3</title><sparkle:version>45</sparkle:version><sparkle:shortVersionString>1.2.3</sparkle:shortVersionString>
<enclosure url="https://github.com/o/r/releases/download/v1.2.3/IronPet-1.2.3.zip" length="1" type="application/octet-stream" sparkle:edSignature="x"/></item>
</channel></rss>"""
DESKTOP_FEED = CLEAN_FEED.replace("IronPet-1.2.3.zip", "IronPet-Desktop-1.2.3.zip")
EMPTY_FEED = '<?xml version="1.0"?><rss version="2.0"><channel><title>IronPet</title></channel></rss>'

BUNDLE_SH = '''cat > "$APP/Contents/Info.plist" <<'PLIST'
  <key>SUFeedURL</key><string>https://github.com/irtazahashmi/ironpet/releases/latest/download/appcast.xml</string>
PLIST'''
NAMES_SH = '''UPDATE_FEED_NAME="appcast-desktop.xml"
UPDATE_FEED_URL="https://github.com/irtazahashmi/ironpet/releases/latest/download/$UPDATE_FEED_NAME"
'''

DEVELOPER_ID = {
    "-dv": "Identifier={ident}\nTeamIdentifier=TEAM123456\n",
    "-r-": "Executable=/x\ndesignated => identifier \"{ident}\" and anchor apple generic and certificate leaf[subject.OU] = \"TEAM123456\"\n",
}
AD_HOC_CDHASH = {"-dv": "Identifier={ident}\nTeamIdentifier=not set\n", "-r-": "designated => cdhash H\"abcdef\"\n"}


def stub_codesign(old_style, satisfied):
    """A `run` for compare_row: describes the old build with `old_style`, and `satisfied` says which new programs pass `--verify -R`."""
    calls = []

    def run(argv):
        calls.append(argv)
        path = argv[-1]
        ident = {"app": "ai.ironpet.desktop", "IronPetHost": "ai.ironpet.desktop.server", "ironpet-front": "ai.ironpet.desktop.front"}
        name = "app" if path.endswith(".app") else os.path.basename(path)
        if argv[1] == "-dv":
            return 0, old_style["-dv"].format(ident=ident[name])
        if argv[1:3] == ["-d", "-r-"]:
            return 0, old_style["-r-"].format(ident=ident[name])
        if argv[1] == "--verify":
            ok = satisfied.get(name, True)
            return (0, "") if ok else (3, f"{path}: does not satisfy its designated Requirement\n")
        raise AssertionError(argv)

    run.calls = calls
    return run


OLD = {"app": "/old/IronPet Desktop.app", "server": "/old/IronPet Desktop.app/Contents/MacOS/IronPetHost", "front": "/old/IronPet Desktop.app/Contents/MacOS/ironpet-front"}
NEW = {k: v.replace("/old/", "/new/") for k, v in OLD.items()}


class Refusals(unittest.TestCase):
    def setUp(self):
        self.home = tempfile.mkdtemp()

    def test_a_clean_setup_is_allowed(self):
        self.assertIsNone(duc.refusal(duc.BUNDLE_ID, [50000, 50001], "/tmp/x/data", "/tmp/x/config", "/tmp/x/test.keychain-db", "/tmp/x/Applications", self.home))

    def test_the_installed_apps_bundle_ids_are_refused(self):
        for bundle_id in ("ai.ironpet.desktop", "dev.ironpet.app"):
            self.assertIn("installed app", duc.refusal(bundle_id, [], home=self.home))
        self.assertIn("not a test id", duc.refusal("com.example.other", [], home=self.home))

    def test_ports_47380_to_47382_are_refused(self):
        for port in (47380, 47381, 47382):
            self.assertIn(str(port), duc.refusal(duc.BUNDLE_ID, [50000, port], home=self.home))
        self.assertIsNone(duc.refusal(duc.BUNDLE_ID, [47383], home=self.home))

    def test_the_real_data_folder_is_refused(self):
        real = os.path.join(self.home, ".ironpet")
        self.assertIn("inside", duc.refusal(duc.BUNDLE_ID, [], root=real, home=self.home))
        self.assertIn("inside", duc.refusal(duc.BUNDLE_ID, [], config_dir=os.path.join(real, "x"), home=self.home))

    def test_the_login_keychain_is_refused(self):
        login = os.path.join(self.home, "Library", "Keychains", "login.keychain-db")
        self.assertIn("login keychain", duc.refusal(duc.BUNDLE_ID, [], keychain=login, home=self.home))
        self.assertIn("not a keychain file", duc.refusal(duc.BUNDLE_ID, [], keychain="/tmp/x/secrets.txt", home=self.home))

    def test_an_install_folder_in_applications_is_refused(self):
        self.assertIn("real apps", duc.refusal(duc.BUNDLE_ID, [], install_dir="/Applications", home=self.home))
        self.assertIn("real apps", duc.refusal(duc.BUNDLE_ID, [], install_dir=os.path.join(self.home, "Applications"), home=self.home))


class Feed(unittest.TestCase):
    swift = duc.swift_feed_url(BUNDLE_SH)
    desktop = duc.desktop_feed_url(NAMES_SH)

    def test_the_two_feed_urls_come_from_the_templates(self):
        self.assertEqual(self.swift, "https://github.com/irtazahashmi/ironpet/releases/latest/download/appcast.xml")
        self.assertEqual(self.desktop, "https://github.com/irtazahashmi/ironpet/releases/latest/download/appcast-desktop.xml")

    def test_the_real_files_give_different_urls(self):
        swift = duc.swift_feed_url(open(os.path.join(duc.REPO, "scripts", "bundle.sh")).read())
        desktop = duc.desktop_feed_url(open(os.path.join(duc.REPO, "desktop", "release", "macos", "names.sh")).read())
        self.assertTrue(swift and desktop and swift != desktop, (swift, desktop))

    def test_a_clean_feed_passes_and_is_listed(self):
        enclosures = duc.parse_feed(CLEAN_FEED)
        self.assertEqual([e[0] for e in enclosures], ["IronPet-1.2.3.zip"])
        self.assertEqual(duc.judge_feed(enclosures, self.swift, self.desktop), [])

    def test_a_desktop_enclosure_fails(self):
        problems = duc.judge_feed(duc.parse_feed(DESKTOP_FEED), self.swift, self.desktop)
        self.assertEqual(len(problems), 1)
        self.assertIn("IronPet-Desktop-1.2.3.zip", problems[0])

    def test_a_feed_with_no_enclosure_fails(self):
        problems = duc.judge_feed(duc.parse_feed(EMPTY_FEED), self.swift, self.desktop)
        self.assertTrue(any("no enclosure" in p for p in problems))

    def test_an_unreadable_feed_url_fails(self):
        problems = duc.judge_feed(duc.parse_feed(CLEAN_FEED), None, self.desktop)
        self.assertTrue(any("SUFeedURL" in p for p in problems))
        problems = duc.judge_feed(duc.parse_feed(CLEAN_FEED), self.swift, None)
        self.assertTrue(any("names.sh" in p for p in problems))

    def test_equal_feed_urls_fail(self):
        problems = duc.judge_feed(duc.parse_feed(CLEAN_FEED), self.desktop, self.desktop)
        self.assertTrue(any("equals the desktop feed URL" in p for p in problems))

    def test_text_that_is_not_xml_is_an_error(self):
        with self.assertRaises(ValueError):
            duc.parse_feed("<html>not a feed")

    def test_the_feed_command_exits_1_for_a_desktop_enclosure_and_0_for_a_clean_one(self):
        for text, code in ((CLEAN_FEED, 0), (DESKTOP_FEED, 1), (EMPTY_FEED, 1)):
            response = mock.MagicMock()
            response.__enter__.return_value.read.return_value = text.encode()
            with mock.patch("urllib.request.urlopen", return_value=response), redirect_stdout(io.StringIO()):
                self.assertEqual(duc.cmd_feed(argparse.Namespace(url="https://example.invalid/appcast.xml")), code, text[:60])


class Requirement(unittest.TestCase):
    def test_a_developer_id_requirement_is_satisfied_by_a_new_build(self):
        rows, ok = duc.compare_builds(OLD, NEW, stub_codesign(DEVELOPER_ID, {}))
        self.assertTrue(ok)
        self.assertEqual([r["program"] for r in rows], ["app", "server", "front"])
        self.assertEqual(rows[1]["identifier"], "ai.ironpet.desktop.server")
        self.assertEqual(rows[1]["team"], "TEAM123456")

    def test_it_passes_the_old_requirement_to_codesign_for_the_new_file(self):
        run = stub_codesign(DEVELOPER_ID, {})
        duc.compare_builds(OLD, NEW, run)
        verify = [c for c in run.calls if c[1] == "--verify"]
        self.assertEqual(len(verify), 3)
        self.assertEqual(verify[0][-1], NEW["app"])
        self.assertTrue(verify[0][2].startswith('-R=identifier "ai.ironpet.desktop" and anchor apple generic'), verify[0])

    def test_one_program_that_fails_fails_the_check(self):
        for broken in ("IronPetHost", "ironpet-front", "app"):
            _, ok = duc.compare_builds(OLD, NEW, stub_codesign(DEVELOPER_ID, {broken: False}))
            self.assertFalse(ok, broken)

    def test_a_cdhash_only_ad_hoc_requirement_fails_for_a_new_build(self):
        # With the old build's cdhash as its requirement, a rebuilt program does not satisfy it.
        _, ok = duc.compare_builds(OLD, NEW, stub_codesign(AD_HOC_CDHASH, {"app": False, "IronPetHost": False, "ironpet-front": False}))
        self.assertFalse(ok)

    def test_an_ad_hoc_build_reports_no_team(self):
        rows, _ = duc.compare_builds(OLD, NEW, stub_codesign(AD_HOC_CDHASH, {}))
        self.assertTrue(all(r["team"] is None for r in rows))

    def test_an_old_build_without_a_requirement_fails(self):
        row = duc.compare_row("app", OLD["app"], NEW["app"], lambda argv: (0, "nothing useful\n"))
        self.assertFalse(row["ok"])
        self.assertIn("no designated requirement", row["detail"])

    def test_the_rows_say_pass_or_fail_per_program(self):
        rows, _ = duc.compare_builds(OLD, NEW, stub_codesign(DEVELOPER_ID, {"IronPetHost": False}))
        text = duc.format_rows(rows)
        self.assertIn("PASS app:", text)
        self.assertIn("FAIL server:", text)
        self.assertIn("identifier ai.ironpet.desktop.server, team TEAM123456", text)

    def test_identity_and_requirement_parsing(self):
        self.assertEqual(duc.identity_of("Identifier=a.b\nTeamIdentifier=T1\n"), ("a.b", "T1"))
        self.assertEqual(duc.identity_of("Identifier=a.b\nTeamIdentifier=not set\n"), ("a.b", None))
        self.assertEqual(duc.requirement_of("Executable=/x\ndesignated => identifier \"a\"\n"), 'identifier "a"')
        self.assertEqual(duc.requirement_of('Executable=/x\n# designated => cdhash H"ab"\n'), 'cdhash H"ab"')
        self.assertIsNone(duc.requirement_of("Executable=/x\n"))


class CompareCommand(unittest.TestCase):
    """`compare OLD NEW` with stubbed codesign and hdiutil: it reports each program, exits 0 only when all three satisfy, and mounts read-only."""

    def run_compare(self, satisfied):
        calls = []

        def fake(argv, **kw):
            calls.append(argv)
            if argv[0] == "hdiutil" and argv[1] == "attach":
                mountpoint = argv[argv.index("-mountpoint") + 1]
                os.makedirs(os.path.join(mountpoint, "IronPet Desktop.app"))
                return 0, ""
            if argv[0] == "hdiutil":
                return 0, ""
            return stub_codesign(DEVELOPER_ID, satisfied)(argv)

        out = io.StringIO()
        with mock.patch.object(duc, "run_cmd", fake), redirect_stdout(out):
            code = duc.cmd_compare(argparse.Namespace(old="/x/old.dmg", new="/x/new.dmg"))
        return code, out.getvalue(), calls

    def test_three_satisfied_programs_exit_0(self):
        code, out, calls = self.run_compare({})
        self.assertEqual(code, 0, out)
        for name in ("app", "server", "front"):
            self.assertIn(f"PASS {name}:", out)

    def test_one_unsatisfied_program_exits_1(self):
        code, out, _ = self.run_compare({"ironpet-front": False})
        self.assertEqual(code, 1)
        self.assertIn("FAIL front:", out)

    def test_it_mounts_read_only_without_a_window_and_detaches_and_opens_nothing(self):
        _, _, calls = self.run_compare({})
        attaches = [c for c in calls if c[:2] == ["hdiutil", "attach"]]
        self.assertEqual(len(attaches), 2)
        for c in attaches:
            self.assertTrue({"-nobrowse", "-readonly"} <= set(c), c)
        self.assertEqual(len([c for c in calls if c[:2] == ["hdiutil", "detach"]]), 2)
        self.assertFalse([c for c in calls if c[0] in ("open", "ditto", "cp", "installer")], "the comparison installed or opened something")


class Snapshot(unittest.TestCase):
    before = {
        "chat_threads": {"threads": [{"id": "t1", "title": "made-up chat"}]},
        "automations": {"automations": [{"id": "stretch", "next_run": 100}]},
        "config_keys": {"updateCheckUnknownKey": {"keep": "bool"}},
        "api_key_titles": ["Made-up key"],
        "pairing_file": "abc",
    }

    def after(self):
        import copy
        return copy.deepcopy(self.before)

    def test_equal_snapshots_have_no_difference(self):
        self.assertEqual(duc.snapshot_diff(self.before, self.after()), [])

    def test_a_next_run_difference_is_allowed(self):
        a = self.after()
        a["automations"]["automations"][0]["next_run"] = 999
        self.assertEqual(duc.snapshot_diff(self.before, a), [])

    def test_a_lost_chat_thread_is_a_difference(self):
        a = self.after()
        a["chat_threads"]["threads"] = []
        self.assertTrue(duc.snapshot_diff(self.before, a))

    def test_a_lost_unknown_config_key_a_lost_saved_key_and_a_changed_pairing_are_differences(self):
        a = self.after()
        del a["config_keys"]["updateCheckUnknownKey"]
        a["api_key_titles"] = []
        a["pairing_file"] = "changed"
        found = duc.snapshot_diff(self.before, a)
        self.assertIn("config_keys.updateCheckUnknownKey", found)
        self.assertIn("api_key_titles", found)
        self.assertIn("pairing_file", found)


class Environment(unittest.TestCase):
    def test_ls_environment_has_the_test_variables(self):
        env = duc.ls_environment("/t/data", "/t/cfg", "/t/k.keychain-db", 50010, 50011, "/t/s.e2e", "/t/out")
        for name in ("IRONPET_ROOT", "IRONPET_DESKTOP_CONFIG", "IRONPET_DESKTOP_KEYCHAIN", "IRONPET_SERVER_KEYCHAIN", "IRONPET_SWIFT_KEYCHAIN",
                     "IRONPET_PORT", "IRONPET_FRONT_PORT", "IRONPET_E2E_SCRIPT", "IRONPET_E2E_OUT", "IRONPET_E2E_TAKEOVER"):
            self.assertIn(name, env)
        self.assertTrue(all(isinstance(v, str) for v in env.values()), "LSEnvironment holds strings only")
        self.assertEqual(env["IRONPET_DESKTOP_KEYCHAIN"], "/t/k.keychain-db")
        self.assertNotIn("47380", env.values())

    def test_the_first_start_question_is_answered_in_the_made_up_config(self):
        self.assertEqual(duc.settings_seed(), {"server_choice": "local"})

    def test_the_two_phase_scripts(self):
        first = duc.phase_script("before", "/r", "/g", "/d").splitlines()
        self.assertEqual(first, ["wait-file /r", "check-updates", "wait-update-ready 180", "dump-updates", "wait-file /g", "restart-to-update"])
        second = duc.phase_script("after", "/r", "/g", "/d").splitlines()
        self.assertEqual(second, ["dump-updates", "wait 8", "dump", "wait-file /d", "quit-and-stop"])

    def test_sparkle_state_folders_are_named_by_bundle_id(self):
        folders = duc.sparkle_dirs(duc.BUNDLE_ID, "/h")
        self.assertIn("/h/Library/Caches/dev.ironpet.test1348", folders)
        self.assertTrue(all(duc.BUNDLE_ID in f for f in folders))

    def test_access_log_paths(self):
        log = '127.0.0.1 - "GET /appcast-desktop.xml HTTP/1.1" 200\n127.0.0.1 - "GET /IronPet-Desktop-1.zip HTTP/1.1" 200\n'
        self.assertEqual(duc.access_log_paths(log), ["/appcast-desktop.xml", "/IronPet-Desktop-1.zip"])


class Signed(unittest.TestCase):
    def args(self, **kw):
        d = tempfile.mkdtemp()
        files = {}
        for name in ("old.dmg", "new.zip", "key"):
            files[name] = os.path.join(d, name)
            with open(files[name], "w") as f:
                f.write("x")
        base = dict(old=files["old.dmg"], new=files["new.zip"], key_file=files["key"])
        base.update(kw)
        return argparse.Namespace(**base)

    def test_outside_a_vm_it_refuses_before_touching_anything(self):
        for output in ("0\n", "", "garbage"):
            with self.assertRaises(duc.Refused) as caught:
                duc.signed_plan(self.args(), output)
            self.assertIn("not a virtual machine", str(caught.exception))

    def test_the_command_refuses_with_exit_2_and_runs_nothing_else_when_sysctl_says_0(self):
        calls = []

        def fake(argv, **kw):
            calls.append(argv)
            return 0, "0\n"

        err = io.StringIO()
        with mock.patch.object(duc, "run_cmd", fake), mock.patch.object(duc, "Signed") as signed, redirect_stderr(err):
            code = duc.cmd_signed(self.args())
        self.assertEqual(code, 2)
        self.assertEqual(calls, [["sysctl", "-n", "kern.hv_vmm_present"]])
        signed.assert_not_called()
        self.assertIn("REFUSED", err.getvalue())

    def test_in_a_vm_the_plan_names_the_steps(self):
        steps = duc.signed_plan(self.args(), "1\n")
        self.assertEqual(steps[0], "install OLD")
        self.assertIn("quit so Sparkle installs", steps)

    def test_sparkle_reset_commands_delete_only_sparkles_keys(self):
        self.assertEqual(duc.sparkle_reset_commands("ai.ironpet.desktop"),
                         [["defaults", "delete", "ai.ironpet.desktop", "SULastCheckTime"],
                          ["defaults", "delete", "ai.ironpet.desktop", "SUSkippedVersion"]])

    def test_serving_the_new_build_clears_sparkles_last_check_after_the_feed_is_set(self):
        signed = duc.Signed(self.args(), [])
        self.addCleanup(shutil.rmtree, signed.tmp, True)
        calls = []
        with mock.patch.object(duc, "run_cmd", lambda argv, **k: calls.append(argv) or (0, "")), \
                mock.patch.object(duc, "write_feed"), mock.patch.object(duc, "serve", return_value=mock.Mock()):
            signed.serve_new()
        feed = [i for i, a in enumerate(calls) if a[:4] == ["defaults", "write", "ai.ironpet.desktop", "SUFeedURL"]]
        reset = [i for i, a in enumerate(calls) if a[:2] == ["defaults", "delete"]]
        self.assertEqual(len(feed), 1)
        self.assertEqual([calls[i][3] for i in reset], ["SULastCheckTime", "SUSkippedVersion"])
        self.assertGreater(reset[0], feed[0])

    def test_the_run_deletes_the_sparkle_keys_again_at_the_end(self):
        signed = duc.Signed(self.args(), ["x"])
        self.addCleanup(shutil.rmtree, signed.tmp, True)
        calls = []
        with mock.patch.object(duc, "run_cmd", lambda argv, **k: calls.append(argv) or (0, "")), \
                mock.patch.object(duc.sc, "run_steps", lambda steps: (0, None, None)), redirect_stdout(io.StringIO()):
            signed.run()
        self.assertIn(["defaults", "delete", "ai.ironpet.desktop", "SULastCheckTime"], calls)
        self.assertIn(["defaults", "delete", "ai.ironpet.desktop", "SUSkippedVersion"], calls)
        self.assertIn(["defaults", "delete", "ai.ironpet.desktop", "SUFeedURL"], calls)

    def waiting(self, log_text_after_hint):
        """A Signed whose access log shows the feed read only after the first wait timed out."""
        signed = duc.Signed(self.args(), [])
        self.addCleanup(shutil.rmtree, signed.tmp, True)
        log = os.path.join(signed.tmp, "access.log")
        open(log, "w").close()
        out = io.StringIO()
        state = "SUFeedURL = x;\nOther = 1;\nSULastCheckTime = \"2026-12-30\";\n"

        def fake(argv, **k):
            if argv[:2] == ["defaults", "read"]:
                open(log, "w").write(log_text_after_hint)  # the click happens after the line is printed
                return 0, state
            return 0, ""
        return signed, log, out, fake

    def test_when_sparkle_stays_silent_the_script_names_the_click_once_and_keeps_waiting(self):
        signed, log, out, fake = self.waiting('"GET /appcast-desktop.xml HTTP/1.1"\n"GET /IronPet-Desktop-2.zip HTTP/1.1"\n')
        with mock.patch.object(duc, "run_cmd", fake), mock.patch.object(duc, "FEED_WAIT", 0.1), \
                mock.patch.object(duc, "FEED_WAIT_AFTER_HINT", 1), mock.patch.object(duc, "ARCHIVE_WAIT", 1), redirect_stdout(out):
            signed.wait_for_sparkle(log)
        self.assertEqual(out.getvalue().count(duc.CLICK_HINT), 1)
        self.assertIn("press Check now", duc.CLICK_HINT)
        self.assertIn("SULastCheckTime", out.getvalue())
        self.assertIn("SUFeedURL", out.getvalue())
        self.assertNotIn("Other", out.getvalue())

    def test_when_the_feed_is_never_read_it_fails_with_the_existing_message_after_the_hint(self):
        signed, log, out, fake = self.waiting("")
        with mock.patch.object(duc, "run_cmd", fake), mock.patch.object(duc, "FEED_WAIT", 0.1), \
                mock.patch.object(duc, "FEED_WAIT_AFTER_HINT", 0.1), redirect_stdout(out):
            with self.assertRaises(duc.sc.StepFailed) as caught:
                signed.wait_for_sparkle(log)
        self.assertIn("Sparkle did not read the feed", str(caught.exception))
        self.assertEqual(out.getvalue().count(duc.CLICK_HINT), 1)

    def test_when_sparkle_reads_the_feed_at_once_no_click_is_named(self):
        signed, log, out, fake = self.waiting("")
        open(log, "w").write('"GET /appcast-desktop.xml HTTP/1.1"\n"GET /IronPet-Desktop-2.zip HTTP/1.1"\n')
        with mock.patch.object(duc, "run_cmd", fake), redirect_stdout(out):
            signed.wait_for_sparkle(log)
        self.assertEqual(out.getvalue(), "")

    def test_the_arguments_are_checked(self):
        with self.assertRaises(duc.Refused):
            duc.signed_plan(self.args(old="/nope/old.dmg"), "1\n")
        with self.assertRaises(duc.Refused):
            duc.signed_plan(self.args(new=self.args().old), "1\n")  # a .dmg where the archive goes
        with self.assertRaises(duc.Refused):
            duc.signed_plan(self.args(key_file="/nope/key"), "1\n")

    def test_a_key_file_inside_the_repository_is_refused(self):
        inside = os.path.join(duc.REPO, "scripts", "desktop_update_check.py")
        with self.assertRaises(duc.Refused) as caught:
            duc.signed_plan(self.args(key_file=inside), "1\n")
        self.assertIn("inside the repository", str(caught.exception))

    def test_the_hypervisor_flag(self):
        self.assertTrue(duc.hypervisor_present("1\n"))
        self.assertFalse(duc.hypervisor_present("0\n"))

    def test_the_newest_loopback_pairing_code_is_used(self):
        log = ("ironpet host listening port=47380 secure=none kind=mac front=47381\n"
               "pairing loopback ironpet://pair?u=http://127.0.0.1:47380&c=old-CODE_1\n"
               "tls folder /Users/x/.ironpet/tls\n"
               "pairing loopback ironpet://pair?u=http://127.0.0.1:47380&c=new-CODE_2\n")
        self.assertEqual(duc.loopback_pairing_code(log), "new-CODE_2")
        self.assertIsNone(duc.loopback_pairing_code("ironpet host listening port=47380\n"))

    def test_the_made_up_device_pairs_with_the_ask_flow_because_the_app_uses_up_the_first_start_code(self):
        signed = duc.Signed(self.args(), [])
        self.addCleanup(shutil.rmtree, signed.tmp, True)
        calls = []

        def http(method, base, path, body=None, headers=None, **kw):
            calls.append((method, path))
            if path == "/v1/pair":
                return 401, {"error": {"code": "unauthorized"}}  # the app paired itself with that code already
            if path == "/v1/pair/ask":
                return 202, {"pairing_id": "p1", "secret": "s1"}
            if path.endswith("/reveal"):
                return 200, {}
            return 200, {"status": "allowed", "token": "made-up-device-token"}

        with mock.patch.object(duc.sc, "http", http):
            token = signed.pair_made_up_device()
        self.assertEqual(token, "made-up-device-token")
        self.assertNotIn(("POST", "/v1/pair"), calls)
        self.assertIn(("POST", "/v1/pair/ask"), calls)

    def test_the_update_is_checked_with_the_token_of_the_paired_device_not_the_agent_listener_token(self):
        signed = duc.Signed(self.args(), [])
        self.addCleanup(shutil.rmtree, signed.tmp, True)
        signed.old_version, signed.token = "1", "made-up-device-token"
        seen = []

        class Answer:
            status = 200

        def urlopen(request, timeout=None):
            seen.append(request.get_header("Authorization"))
            return Answer()

        with mock.patch.object(duc, "run_cmd", lambda *a, **k: (0, "")), mock.patch.object(duc, "plist_value", lambda *a: "2"), \
                mock.patch.object(duc.urllib.request, "urlopen", urlopen):
            signed.second_run()
        self.assertEqual(seen, ["Bearer made-up-device-token"])


class Keygen(unittest.TestCase):
    def test_it_writes_a_private_key_with_mode_0600_and_prints_the_public_key(self):
        if not duc.find_openssl():
            self.skipTest("no openssl with Ed25519")
        d = os.path.join(tempfile.mkdtemp(), "keys")
        out = io.StringIO()
        with redirect_stdout(out):
            code = duc.cmd_keygen(argparse.Namespace(dir=d))
        self.assertEqual(code, 0)
        private = os.path.join(d, "update-test-key.private")
        self.assertEqual(os.stat(private).st_mode & 0o777, 0o600)
        seed = open(private).read().strip()
        self.assertRegex(seed, r"^[0-9A-Za-z+/]{43}=$")
        public = [l.split(": ", 1)[1] for l in out.getvalue().splitlines() if l.startswith("update_test_key: ")][0]
        self.assertRegex(public, r"^[0-9A-Za-z+/]{43}=$")
        self.assertNotIn(seed, out.getvalue(), "the private key was printed")
        self.assertNotEqual(seed, public)

    def test_a_second_keygen_in_the_same_folder_is_refused_without_a_traceback(self):
        d = tempfile.mkdtemp()
        with redirect_stdout(io.StringIO()):
            self.assertEqual(duc.cmd_keygen(argparse.Namespace(dir=d)), 0)
        err = io.StringIO()
        with redirect_stderr(err), redirect_stdout(io.StringIO()):
            self.assertEqual(duc.cmd_keygen(argparse.Namespace(dir=d)), 2)
        self.assertIn("does not overwrite", err.getvalue())

    def test_a_folder_inside_the_repository_is_refused(self):
        folder = os.path.join(duc.REPO, "scripts", "keys-must-not-exist")
        err = io.StringIO()
        with redirect_stderr(err):
            code = duc.cmd_keygen(argparse.Namespace(dir=folder))
        self.assertEqual(code, 2)
        self.assertFalse(os.path.exists(folder))
        self.assertIn("inside the repository", err.getvalue())

    def test_a_link_into_the_repository_is_refused_too(self):
        link = os.path.join(tempfile.mkdtemp(), "link")
        os.symlink(duc.REPO, link)
        with redirect_stderr(io.StringIO()):
            self.assertEqual(duc.cmd_keygen(argparse.Namespace(dir=os.path.join(link, "k"))), 2)
        self.assertFalse(os.path.exists(os.path.join(duc.REPO, "k")))


if __name__ == "__main__":
    unittest.main()
