"""Ad-hoc sign a disposable *Debug* bundle, not an upstream distribution build."""
import plistlib
import subprocess
import sys
import tempfile
from pathlib import Path


ROOT = Path(__file__).resolve().parent.parent
APP_ID = "sh.pluk.md-preview.dev"


def sign(bundle, expected_id, source_entitlements):
    info_path = bundle / "Contents/Info.plist"
    info = plistlib.loads(info_path.read_bytes())
    if info["CFBundleIdentifier"] != expected_id:
        raise ValueError(f"Not the expected Debug product: {bundle}")

    # No developer certificate means no claim on the maintainer's app group.
    # Store appearance settings in each Debug bundle's own defaults domain.
    info["MarkdownPreviewAppGroupIdentifier"] = expected_id
    if expected_id == APP_ID:
        info["SUEnableAutomaticChecks"] = False
        info.pop("SentryDSN", None)
    info_path.write_bytes(plistlib.dumps(info))

    entitlements = plistlib.loads((ROOT / source_entitlements).read_bytes()
                                  .replace(b"$(PRODUCT_BUNDLE_IDENTIFIER)", expected_id.encode()))
    del entitlements["com.apple.security.application-groups"]
    assert entitlements["com.apple.security.app-sandbox"] is True
    with tempfile.NamedTemporaryFile(suffix=".plist") as temp:
        plistlib.dump(entitlements, temp)
        temp.flush()
        subprocess.run(["codesign", "--force", "--sign", "-", "--entitlements", temp.name, bundle], check=True)


if __name__ == "__main__":
    app = Path(sys.argv[1])
    if plistlib.loads((app / "Contents/Info.plist").read_bytes())["CFBundleIdentifier"] != APP_ID:
        raise ValueError("Expected the personal Debug build")
    # Xcode strips headers/modules when embedding a framework. With its
    # signing phase disabled the vendor seal may no longer match that copy.
    # Seal the embedded frameworks before signing their enclosing app; don't
    # blanket-sign with --deep, which can discard XPC helper entitlements.
    for framework in sorted((app / "Contents/Frameworks").glob("*.framework")):
        subprocess.run(["codesign", "--force", "--sign", "-", framework], check=True)
        subprocess.run(["codesign", "--verify", "--deep", "--strict", framework], check=True)
    sign(app / "Contents/PlugIns/MarkdownPreviewQuickLook.appex", APP_ID + ".quick-look",
         "quick-look/quick-look.entitlements")
    sign(app, APP_ID, "md-preview/md-preview.entitlements")
    subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True)
