#!/usr/bin/env python3
"""Create a Sparkle-signed universal archive and feed for GitHub Releases."""
import base64
import os
import pathlib
import plistlib
import re
import subprocess
import sys
import xml.etree.ElementTree as ET

app = pathlib.Path("build/AutoHosts.app")
info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
version = info["CFBundleShortVersionString"]
build = info["CFBundleVersion"]
if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version) or not build.isdecimal():
    sys.exit("Invalid release version in Info.plist")
repo = os.environ["GITHUB_REPOSITORY"]
tool = pathlib.Path(subprocess.check_output(["Scripts/sparkle.sh"], text=True).strip()) / "bin/sign_update"
seed = os.environ["AUTOHOSTS_UPDATE_KEY"].strip()
# Verify the archive and feed with the exact public key embedded in the app.
subprocess.run(["xcrun", "swift", "-e", """
import CryptoKit
import Foundation
let seed = FileHandle.standardInput.readDataToEndOfFile()
let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
guard key.publicKey.rawRepresentation.base64EncodedString() == CommandLine.arguments[1] else { exit(1) }
""", info["SUPublicEDKey"]], input=base64.b64decode(seed, validate=True), check=True)

def signature(*args):
    return subprocess.run([tool, "--ed-key-file", "-", *args], input=seed, text=True,
                          stdout=subprocess.PIPE, check=True).stdout.strip()

out = pathlib.Path("build/release")
out.mkdir(exist_ok=True)
archive = out / f"AutoHosts-{version}-macOS-universal.zip"
for name in ("AutoHosts", "AutoHostsWriter"):
    subprocess.run(["lipo", "-verify_arch", "arm64", "x86_64", app / "Contents/MacOS" / name], check=True)
subprocess.run(["codesign", "--verify", "--strict", "--deep", app], check=True)
subprocess.run(["ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", app, archive], check=True)
sig = signature("-p", archive)
signature("--verify", archive, sig)
sparkle = "http://www.andymatuschak.org/xml-namespaces/sparkle"
custom = "https://github.com/arnolixi/AutoHosts"
ET.register_namespace("sparkle", sparkle)
ET.register_namespace("autohosts", custom)
rss = ET.Element("rss", version="2.0")
channel = ET.SubElement(rss, "channel")
ET.SubElement(channel, "title").text = "AutoHosts"
item = ET.SubElement(channel, "item")
ET.SubElement(item, "title").text = f"AutoHosts {version}"
for field, value in (("version", build), ("shortVersionString", version), ("minimumSystemVersion", info["LSMinimumSystemVersion"])):
    ET.SubElement(item, f"{{{sparkle}}}{field}").text = value
ET.SubElement(item, f"{{{custom}}}writer").text = info["AutoHostsMachService"]
ET.SubElement(item, "enclosure", {"url": f"https://github.com/{repo}/releases/download/v{version}/{archive.name}",
                                 "type": "application/octet-stream", "length": str(archive.stat().st_size),
                                 f"{{{sparkle}}}edSignature": sig})
feed = out / "appcast.xml"
ET.indent(rss)
ET.ElementTree(rss).write(feed, encoding="utf-8", xml_declaration=True)
signature(feed)
signature("--verify", feed)
