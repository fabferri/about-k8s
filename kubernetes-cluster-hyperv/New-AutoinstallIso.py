"""Build a node-specific unattended Ubuntu Server ISO for Hyper-V.

Called by New-HyperVKubernetesCluster.ps1 using native Windows Python and
pycdlib; no WSL or Linux tools are required on the host.

Inputs are the original Ubuntu Server ISO, a new destination ISO path, and a
JSON configuration containing an autoinstall version 1 mapping. The builder:
  - Embeds the configuration as autoinstall.yaml (JSON is valid YAML).
  - Enables the autoinstall kernel argument and shortens the GRUB timeout.
  - Updates checksums for changed files and the added configuration.
  - Preserves Rock Ridge/Joliet filenames and the UEFI El Torito boot image.

Subiquity reads autoinstall.yaml directly from the installation media. This is
not a cloud-init user-data file or a NoCloud seed. Ubuntu still runs cloud-init
in the guest; the separate SSH bootstrap waits for it before configuring
Kubernetes. This helper only prepares installation media.

The source ISO is never modified, and existing destination files are rejected.
Output is intended for optical UEFI boot in generation 2 Hyper-V VMs, not for
writing to a USB drive.
"""

import argparse
import hashlib
import io
import json
import re
from pathlib import Path

import pycdlib


def build_iso(source: Path, destination: Path, configuration: Path) -> None:
    if source.resolve() == destination.resolve() or destination.exists():
        raise ValueError("The destination must be a new file, not the source ISO.")
    config = json.loads(configuration.read_text(encoding="utf-8-sig"))
    if config.get("autoinstall", {}).get("version") != 1:
        raise ValueError("Expected an autoinstall version 1 configuration.")

    iso = pycdlib.PyCdlib()
    buffers: list[io.BytesIO] = []
    try:
        iso.open(str(source))
        if not iso.has_rock_ridge() or not iso.has_joliet():
            raise ValueError("Expected the Rock Ridge/Joliet Ubuntu Server ISO.")
        catalog = iso.eltorito_boot_catalog
        if catalog is None or not any(
            section.platform_id == 0xEF for section in catalog.sections
        ):
            raise ValueError("The source ISO has no UEFI boot entry.")

        def read_file(path: str) -> bytes:
            output = io.BytesIO()
            iso.get_file_from_iso_fp(output, rr_path=path)
            return output.getvalue()

        replacements: dict[str, bytes] = {}
        for path in ("/boot/grub/grub.cfg", "/boot/grub/loopback.cfg"):
            text = read_file(path).decode("utf-8")
            text, count = re.subn(
                r"(?m)^(\s*linux\s+/casper/\S+)([^\n]*)",
                r"\1 autoinstall\2",
                text,
            )
            if count == 0:
                raise ValueError(f"No Ubuntu kernel command found in {path}.")
            if path.endswith("/grub.cfg"):
                text, count = re.subn(r"(?m)^set timeout=\d+\s*$", "set timeout=1", text)
                if count != 1:
                    raise ValueError("Expected one GRUB timeout setting.")
            replacements[path] = text.encode("utf-8")

        replacements["/autoinstall.yaml"] = (
            json.dumps(config, indent=2) + "\n"
        ).encode("utf-8")
        checksums = []
        for line in read_file("/md5sum.txt").decode("utf-8").splitlines():
            digest, name = line.split(maxsplit=1)
            path = "/" + name.removeprefix("*").removeprefix("./")
            if path in replacements:
                digest = hashlib.md5(replacements[path]).hexdigest()
            checksums.append(f"{digest}  {name}")
        checksums.append(
            f"{hashlib.md5(replacements['/autoinstall.yaml']).hexdigest()}"
            "  ./autoinstall.yaml"
        )
        replacements["/md5sum.txt"] = ("\n".join(checksums) + "\n").encode("utf-8")

        for path, content in replacements.items():
            if path == "/autoinstall.yaml":
                iso_path = "/AUTOINSTALL.YAML;1"
            else:
                record = iso.get_record(rr_path=path)
                iso_path = iso.full_path_from_dirrecord(record)
                iso.rm_file(iso_path=iso_path, joliet_path=path)
            buffer = io.BytesIO(content)
            buffers.append(buffer)
            iso.add_fp(
                buffer,
                len(content),
                iso_path=iso_path,
                rr_name=path.rsplit("/", 1)[1],
                joliet_path=path,
                file_mode=0o100644,
            )
        # Optical UEFI boot uses El Torito, not the original USB hybrid partition table.
        if iso.isohybrid_mbr is not None:
            iso.rm_isohybrid()
        iso.write(str(destination))
    finally:
        iso.close()
        for buffer in buffers:
            buffer.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, required=True)
    parser.add_argument("--destination", type=Path, required=True)
    parser.add_argument("--configuration", type=Path, required=True)
    arguments = parser.parse_args()
    build_iso(arguments.source, arguments.destination, arguments.configuration)
