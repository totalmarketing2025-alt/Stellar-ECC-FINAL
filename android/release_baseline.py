"""Select the last public Android release by versionCode, independently of Windows tags."""
import json
import re
import sys

TAG = re.compile(r"v(\d+\.\d+\.\d+\+([1-9]\d*))")
FLOOR = 56


def baseline(releases, version):
    candidate = TAG.fullmatch("v" + version)
    if not candidate:
        raise ValueError("invalid candidate version")
    previous = []
    for release in releases:
        match = TAG.fullmatch(release["tag_name"])
        if match and not release["draft"]:
            previous.append((int(match[2]), match[1], release["assets"]))
    if not previous:
        raise ValueError("no published Android baseline")
    code, base, assets = max(previous, key=lambda item: item[0])
    if code < FLOOR or int(candidate[2]) <= code or int(candidate[2]) > 2100000000:
        raise ValueError(f"need a new Android build code above {max(code, FLOOR)}")
    if sum(entry[0] == code for entry in previous) != 1:
        raise ValueError("ambiguous Android baseline")
    digests = [a.get("digest") for a in assets if a["name"] == "app-release.apk"]
    if len(digests) != 1 or not re.fullmatch(r"sha256:[0-9a-f]{64}", digests[0] or ""):
        raise ValueError("missing or invalid previous APK digest")
    return base, digests[0][7:]


if __name__ == "__main__":
    # gh api --paginate --slurp returns an array of pages.
    pages = json.load(sys.stdin)
    version, digest = baseline((release for page in pages for release in page), sys.argv[1])
    print(f"previous={version}")
    print(f"previous_sha256={digest}")
