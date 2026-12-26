#!/usr/bin/env python3
"""Tests for gen_composio_catalog.py. Run: python3 scripts/test_gen_composio_catalog.py"""
import os, sys, unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import gen_composio_catalog as gen


class Classify(unittest.TestCase):
    def test_managed_oauth_is_a_browser_sign_in(self):
        self.assertEqual(gen.classify("OAUTH2, API_KEY", "Yes"), "browser")
        self.assertEqual(gen.classify("OAUTH1", "Yes"), "browser")

    def test_no_auth(self):
        self.assertEqual(gen.classify("NO_AUTH", "—"), "none")

    def test_dcr_oauth(self):
        self.assertEqual(gen.classify("DCR_OAUTH", "No"), "dcr_oauth")
        self.assertEqual(gen.classify("DCR_OAUTH, API_KEY", "No"), "dcr_oauth")

    def test_oauth_without_a_managed_app_needs_the_users_own(self):
        self.assertEqual(gen.classify("OAUTH2", "No"), "own_app")
        self.assertEqual(gen.classify("OAUTH2, S2S_OAUTH2", "No"), "own_app")

    def test_a_key_beside_unmanaged_oauth_is_an_api_key(self):
        self.assertEqual(gen.classify("OAUTH2, API_KEY", "No"), "api_key")
        self.assertEqual(gen.classify("API_KEY, OAUTH2", "No"), "api_key")
        self.assertEqual(gen.classify("OAUTH2, BEARER_TOKEN", "No"), "api_key")

    def test_everything_else_is_an_api_key(self):
        self.assertEqual(gen.classify("API_KEY", "—"), "api_key")
        self.assertEqual(gen.classify("BASIC", "—"), "api_key")
        self.assertEqual(gen.classify("S2S_OAUTH2", "No"), "api_key")


class Parse(unittest.TestCase):
    TABLE = """| Toolkit | Slug | Tools | Triggers | Auth | Managed App |
|---------|------|-------|----------|------|-------------|
| [Gmail](/toolkits/gmail.md) | `GMAIL` | 60 | 3 | OAUTH2, S2S_OAUTH2 | Yes |
| [Microsoft Teams](/toolkits/microsoft_teams.md) | `MICROSOFT_TEAMS` | 5 | 0 | OAUTH2 | Yes |
| [1password](/toolkits/_1password.md) | `_1PASSWORD` | 6 | 0 | API_KEY | — |
"""

    def test_slugs_are_lowercased_and_rows_classified(self):
        rows = gen.parse(self.TABLE)
        self.assertEqual([r["slug"] for r in rows], ["gmail", "microsoft_teams", "_1password"])
        self.assertEqual([r["sign_in"] for r in rows], ["browser", "browser", "api_key"])
        self.assertEqual(rows[1]["name"], "Microsoft Teams")

    def test_picked_apps_get_order_category_and_description(self):
        rows = gen.build(gen.parse(self.TABLE), [{"slug": "microsoft_teams", "description": "d", "category": "c"}])
        self.assertEqual(rows[1]["order"], 0)
        self.assertEqual(rows[1]["category"], "c")
        self.assertNotIn("order", rows[0])

    def test_direct_apps_carry_route_and_url(self):
        picked = [{"slug": "gmail", "description": "d", "category": "c"},
                  {"slug": "microsoft_teams", "description": "d", "category": "c", "route": "direct", "url": "https://mcp.example.com/mcp"}]
        rows = gen.build(gen.parse(self.TABLE), picked)
        self.assertNotIn("route", rows[0])
        self.assertEqual((rows[1]["route"], rows[1]["url"]), ("direct", "https://mcp.example.com/mcp"))

    def test_a_direct_app_needs_an_https_url(self):
        picked = [{"slug": "gmail", "description": "d", "category": "c", "route": "direct", "url": "http://x"}]
        with self.assertRaises(SystemExit):
            gen.build(gen.parse(self.TABLE), picked)
        with self.assertRaises(SystemExit):
            gen.build(gen.parse(self.TABLE), [{"slug": "gmail", "description": "d", "category": "c", "route": "other"}])

    def test_a_saved_catalog_json_is_a_source_and_old_fields_are_replaced(self):
        import json, tempfile
        rows = gen.parse(self.TABLE)
        rows[0].update(route="direct", url="https://old", order=3)
        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as handle:
            json.dump(rows, handle)
        rebuilt = gen.build(gen.load_rows(handle.name), [{"slug": "gmail", "description": "d", "category": "c"}])
        os.unlink(handle.name)
        self.assertEqual(rebuilt[0]["order"], 0)
        self.assertNotIn("route", rebuilt[0])
        self.assertNotIn("url", rebuilt[0])


if __name__ == "__main__":
    unittest.main()
