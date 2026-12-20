#!/usr/bin/env python3
"""Verify a pinned, public WooCommerce simulator build and summarize its actual Swift inputs."""

import argparse
import json
from pathlib import Path
import plistlib
import runpy
import shlex

HERE = Path(__file__).resolve().parent
service = runpy.run_path(str(HERE / "benchmark-woocommerce-service.py"))
run, require = service["run"], service["require"]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checkout", required=True, type=Path)
    parser.add_argument("--derived-data", required=True, type=Path)
    args = parser.parse_args()
    src, build = args.checkout.resolve(), args.derived_data.resolve() / "Build"
    revision = run("git", "-C", src, "rev-parse", "HEAD").decode().strip()
    require(revision == service["REVISION"], "Unexpected checkout revision")
    run("git", "-C", src, "diff", "--quiet", "HEAD", "--")
    app = build / "Products/Debug-iphonesimulator/WooCommerce.app"
    watch = app / "Watch/Woo Watch App.app"
    plugins = app / "PlugIns"
    products = [
        app, watch, watch / "PlugIns/WatchWidgetsExtension.appex",
        app / "Frameworks/WordPressAuthenticator.framework",
        plugins / "NotificationExtension.appex", plugins / "NotificationServiceExtension.appex",
        plugins / "StoreWidgetsExtension.appex",
    ]
    require(set(plugins.glob("*.appex")) == set(products[4:]), "Unexpected iOS extension inventory")
    run("codesign", "--verify", "--deep", "--strict", app)
    counts = {}
    intermediates = build / "Intermediates.noindex/WooCommerce.build"
    template = (src / "WooCommerce/Credentials/Templates/ApiCredentials-Template.swift").read_bytes()
    for bundle in products:
        platform, sdk = ("WATCHOSSIMULATOR", "watchsimulator") if bundle == watch or watch in bundle.parents else (
            "IOSSIMULATOR", "iphonesimulator")
        info = plistlib.loads((bundle / "Info.plist").read_bytes())
        require(info["DTPlatformName"] == sdk, f"Unexpected platform for {bundle.name}")
        executable = bundle / info["CFBundleExecutable"]
        service["checks"]["executable_metadata"](executable, platform, info)
        target = intermediates / f"Debug-{sdk}" / f"{bundle.stem}.build"
        paths = shlex.split((target / f"Objects-normal/arm64/{bundle.stem}.SwiftFileList").read_text())
        require(paths and len(paths) == len(set(paths)), f"Invalid file list for {bundle.name}")
        counts[bundle.stem] = len(paths)
        if bundle in (app, watch):
            credentials = target / "DerivedSources/ApiCredentials.swift"
            require(str(credentials) in paths and credentials.read_bytes() == template,
                    f"Expected public credentials template in {bundle.name}")
        if bundle == app:
            require(info["CFBundleIdentifier"] == "com.automattic.woocommerce", "Unexpected application")
            image = app / "WooCommerce.debug.dylib" if b"@rpath/WooCommerce.debug.dylib " in run(
                "xcrun", "otool", "-L", executable) else executable
            require(b"dashboard-analytics-hub-button" in image.read_bytes(), "Dashboard probe missing")
    service["verify"](plugins / "NotificationServiceExtension.appex", False)
    print(json.dumps(dict(commit=revision, scheme="WooCommerce", configuration="Debug",
                          public_templates=2, swift_inputs_by_target=counts), indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
