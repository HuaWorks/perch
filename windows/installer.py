"""Build an installed edition from the tested portable artifact and sign its update feed."""
import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
from urllib.request import urlopen
import xml.etree.ElementTree as ET
from zipfile import ZipFile

from package import ROOT, CACHE, OUTPUT

SDK = "WinSparkle-0.9.4"
DIGEST = "6037df37fc263bd1650a1c4949681a9d40ffe991d01f35892a406cb5d103c976"
REPO = "https://github.com/HuaWorks/perch"
NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
INSTALL_ARGS = "/SILENT /SP- /NORESTART /RELAUNCH=1"
ET.register_namespace("sparkle", NS)


def sdk():
    CACHE.mkdir(parents=True, exist_ok=True)
    archive = CACHE / (SDK + ".zip")
    if not archive.exists():
        url = f"https://github.com/vslavik/winsparkle/releases/download/v0.9.4/{archive.name}"
        with urlopen(url, timeout=120) as response:
            data = response.read()
        if hashlib.sha256(data).hexdigest() != DIGEST:
            raise ValueError("Invalid WinSparkle download")
        archive.write_bytes(data)
    if hashlib.sha256(archive.read_bytes()).hexdigest() != DIGEST:
        raise ValueError("Invalid cached WinSparkle SDK")
    return ZipFile(archive)


def signing_tool():
    tool = CACHE / SDK / "winsparkle-tool.exe"
    tool.parent.mkdir(parents=True, exist_ok=True)
    with sdk() as source:
        tool.write_bytes(source.read(SDK + "/bin/winsparkle-tool.exe"))
    return tool


def validate_version(version):
    if not re.fullmatch(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)", version):
        raise ValueError("Expected a stable major.minor.patch version")
    if any(int(part) > 65535 for part in version.split(".")):
        raise ValueError("Version exceeds Windows version resource range")
    return version


def setup_name(version):
    return f"Perch-{validate_version(version)}-Windows-x64-Setup.exe"


def build_setup(version, key, output):
    validate_version(version)
    if len(base64.b64decode(key, validate=True)) != 32:
        raise ValueError("Invalid WinSparkle EdDSA public key")
    compiler = shutil.which("ISCC") or str(Path(os.environ["ProgramFiles(x86)"]) / "Inno Setup 6/ISCC.exe")
    output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory() as staging:
        payload = Path(staging)
        with ZipFile(OUTPUT) as archive:
            archive.extractall(payload)
        runtime = payload / "runtime"
        with sdk() as source:
            (runtime / "WinSparkle.dll").write_bytes(source.read(SDK + "/x64/Release/WinSparkle.dll"))
            for notice in ("COPYING", "COPYING.expat", "AUTHORS"):
                (payload / "licenses" / ("WinSparkle-" + notice)).write_bytes(source.read(SDK + "/" + notice))
        (runtime / "installed-update.json").write_text(json.dumps({"version":version,"public_key":key}), encoding="utf-8")
        subprocess.run([compiler, "/Qp", f"/DVersion={version}", f"/DPayload={payload}",
                        f"/DOutput={output.resolve()}", str(ROOT / "windows/setup.iss")], check=True)
    return output / setup_name(version)


def write_feed(version, file, signature, base_url, arguments=INSTALL_ARGS):
    if len(base64.b64decode(signature, validate=True)) != 64:
        raise ValueError("Invalid EdDSA signature")
    channel = ET.Element("rss", version="2.0")
    rss = ET.SubElement(channel, "channel")
    ET.SubElement(rss, "title").text = "Perch for Windows"
    item = ET.SubElement(rss, "item")
    ET.SubElement(item, "title").text = f"Perch {version}"
    ET.SubElement(item, f"{{{NS}}}version").text = version
    ET.SubElement(item, "enclosure", {
        "url":base_url + "/" + file.name, "length":str(file.stat().st_size), "type":"application/octet-stream",
        f"{{{NS}}}os":"windows-x64", f"{{{NS}}}edSignature":signature, f"{{{NS}}}installerArguments":arguments})
    ET.indent(channel)
    ET.ElementTree(channel).write(file.parent / "windows-appcast.xml", encoding="utf-8", xml_declaration=True)


def sign_setup(version, file, key_file, public_key):
    tool = signing_tool()
    sig = subprocess.check_output([tool, "sign", "--private-key-file", key_file, file], text=True).strip()
    subprocess.run([tool, "verify", "-p", public_key, "-s", sig, file], check=True)
    write_feed(version, file, sig, f"{REPO}/releases/download/v{version}")
    digest = hashlib.sha256(file.read_bytes()).hexdigest()
    file.with_suffix(".exe.sha256").write_text(f"{digest}  {file.name}\n", encoding="ascii")
    return sig


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("action", choices=("build", "sign"))
    p.add_argument("version", type=validate_version)
    p.add_argument("output", type=Path)
    args = p.parse_args()
    key = os.environ["SPARKLE_PUBLIC_KEY"].strip()
    if args.action == "build":
        build_setup(args.version, key, args.output)
    else:
        # The stable-tag job is the only job that receives the persistent signing seed.
        with tempfile.TemporaryDirectory() as tmp:
            private = Path(tmp) / "private.key"
            private.write_text(os.environ.pop("SPARKLE_PRIVATE_KEY").strip(), encoding="ascii")
            sign_setup(args.version, args.output / setup_name(args.version), private, key)
