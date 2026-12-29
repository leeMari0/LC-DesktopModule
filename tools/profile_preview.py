#!/usr/bin/env python3
"""Linux-testable mirror of the module's .mobileconfig builder.

Builds a Configuration profile with one Web Clip payload per selected
LiveContainer guest app. The Objective-C module builds the identical
structure on-device and hands it to SFSafariViewController as a
data:application/x-apple-aspen-config;base64 URL (the same route
LiveContainer itself uses for its App Clip profiles).

Usage:
    profile_preview.py registry.json out.mobileconfig

registry.json: list of objects with keys
    name, bundle_name, container_folder_name (optional), icon_png_base64 (optional)
"""
import base64
import json
import plistlib
import sys
import uuid

# Fixed namespace so re-generating for the same app yields the same
# PayloadIdentifier/UUID and iOS replaces the old clip instead of duplicating.
NS = uuid.uuid5(uuid.NAMESPACE_URL, "lc-desktop-module")


def launch_url(bundle_name: str, container_folder_name: str | None) -> str:
    url = f"livecontainer://livecontainer-launch?bundle-name={bundle_name}"
    if container_folder_name:
        url += f"&container-folder-name={container_folder_name}"
    return url


def build_profile(apps: list[dict]) -> dict:
    payloads = []
    for app in apps:
        bundle_name = app["bundle_name"]
        container = app.get("container_folder_name") or None
        ident = f"com.muse.lcdesktop.{bundle_name}"
        if container:
            ident += f".{container}"
        payload = {
            "FullScreen": True,
            "IgnoreManifestScope": True,
            "IsRemovable": True,
            "Label": app["name"],
            "PayloadDescription": f"Web Clip for launching {app['name']} ({bundle_name}) in LiveContainer",
            "PayloadDisplayName": app["name"],
            "PayloadIdentifier": ident,
            "PayloadType": "com.apple.webClip.managed",
            "PayloadUUID": str(uuid.uuid5(NS, ident)).upper(),
            "PayloadVersion": 1,
            "Precomposed": False,
            "URL": launch_url(bundle_name, container),
        }
        icon_b64 = app.get("icon_png_base64")
        if icon_b64:
            payload["Icon"] = base64.b64decode(icon_b64)
        payloads.append(payload)
    names = ", ".join(a["name"] for a in apps)
    return {
        "ConsentText": {
            "default": f"This profile installs home-screen icons that open {names} in LiveContainer"
        },
        "PayloadContent": payloads,
        "PayloadDescription": "Home-screen icons for LiveContainer guest apps",
        "PayloadDisplayName": "LiveContainer 桌面图标",
        "PayloadIdentifier": "com.muse.lcdesktop.profile",
        "PayloadOrganization": "LC Desktop Module",
        "PayloadRemovalDisallowed": False,
        "PayloadType": "Configuration",
        "PayloadUUID": str(uuid.uuid5(NS, "com.muse.lcdesktop.profile")).upper(),
        "PayloadVersion": 1,
    }


def main() -> int:
    if len(sys.argv) != 3:
        print(__doc__)
        return 2
    with open(sys.argv[1], "r", encoding="utf-8") as fh:
        apps = json.load(fh)
    profile = build_profile(apps)
    with open(sys.argv[2], "wb") as fh:
        plistlib.dump(profile, fh, fmt=plistlib.FMT_XML, sort_keys=False)
    print(f"wrote {sys.argv[2]} with {len(apps)} web clip(s)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
