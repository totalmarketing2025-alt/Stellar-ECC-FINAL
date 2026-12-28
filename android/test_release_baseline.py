import unittest

if __package__:
    from .release_baseline import baseline
else:
    from release_baseline import baseline


def release(tag, digest="f" * 64, draft=False):
    return {"tag_name": tag, "draft": draft,
            "assets": [{"name": "app-release.apk", "digest": "sha256:" + digest}]}


class BaselineTest(unittest.TestCase):
    def test_highest_public_build_not_windows_or_draft(self):
        releases = [release("windows-test-0.1.16-56"), release("v0.1.16+56"),
                    release("v0.1.19+59", draft=True), release("v0.1.15+55")]
        self.assertEqual(baseline(releases, "0.1.17+57"), ("0.1.16+56", "f" * 64))

    def test_reject_ambiguous_missing_and_reused_versions(self):
        latest = release("v0.1.16+56")
        for releases, new in [([], "0.1.17+57"), ([latest], "0.1.17+56"),
                              ([latest, release("v0.1.15+56")], "0.1.17+57"),
                              ([release("v0.1.16+56", "bad")], "0.1.17+57"),
                              ([release("v0.1.15+55")], "0.1.17+57")]:
            with self.assertRaises(ValueError):
                baseline(releases, new)
