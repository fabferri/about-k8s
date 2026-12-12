import hashlib
import importlib.util
import io
import json
import tempfile
import unittest
from pathlib import Path

import pycdlib

MODULE_PATH = Path(__file__).resolve().parents[1] / "New-AutoinstallIso.py"
SPEC = importlib.util.spec_from_file_location("iso_builder", MODULE_PATH)
assert SPEC is not None and SPEC.loader is not None
BUILDER = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(BUILDER)


class IsoBuilderTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.source = self.root / "source.iso"
        self.destination = self.root / "unattended.iso"
        self.configuration = self.root / "autoinstall.json"
        self.configuration.write_text(
            json.dumps({"autoinstall": {"version": 1, "identity": {"hostname": "test"}}})
        )
        self.boot_image = b"EFI boot payload" * 512
        iso = pycdlib.PyCdlib()
        iso.new(interchange_level=3, joliet=3, rock_ridge="1.09")
        buffers = []
        iso.add_directory("/BOOT", rr_name="boot", joliet_path="/boot")
        iso.add_directory("/BOOT/GRUB", rr_name="grub", joliet_path="/boot/grub")
        self.original = {
            "/boot/grub/grub.cfg": b"set timeout=30\nmenuentry 'Install' {\n linux /casper/vmlinuz ---\n}\n",
            "/boot/grub/loopback.cfg": b" linux /casper/vmlinuz iso-scan/filename=${iso_path} ---\n",
            "/payload": b"unchanged payload",
            "/efi.img": self.boot_image,
        }
        checksums = []
        for path, data in self.original.items():
            stream = io.BytesIO(data)
            buffers.append(stream)
            iso.add_fp(
                stream, len(data), iso_path=path.upper() + ";1",
                rr_name=path.rsplit("/", 1)[1], joliet_path=path,
            )
            checksums.append(f"{hashlib.md5(data).hexdigest()}  .{path}")
        data = ("\n".join(checksums) + "\n").encode()
        stream = io.BytesIO(data)
        buffers.append(stream)
        iso.add_fp(
            stream, len(data), iso_path="/MD5SUM.TXT;1",
            rr_name="md5sum.txt", joliet_path="/md5sum.txt",
        )
        iso.add_eltorito("/EFI.IMG;1", platform_id=0xEF, efi=True)
        iso.write(str(self.source))
        iso.close()
        for stream in buffers:
            stream.close()

    def test_build_preserves_payload_boot_entry_and_updates_both_namespaces(self):
        # A BIOS initial entry plus EFI section matches the real Ubuntu source ISO.
        source = pycdlib.PyCdlib()
        try:
            source.open(str(self.source))
            source.rm_eltorito()
            source.add_eltorito("/EFI.IMG;1", platform_id=0)
            source.add_eltorito("/EFI.IMG;1", platform_id=0xEF, efi=True)
            source.write(str(self.root / "hybrid.iso"))
        finally:
            source.close()
        BUILDER.build_iso(self.root / "hybrid.iso", self.destination, self.configuration)
        iso = pycdlib.PyCdlib()
        try:
            iso.open(str(self.destination))
            for namespace in ("rr_path", "joliet_path"):
                for path in ("/boot/grub/grub.cfg", "/boot/grub/loopback.cfg"):
                    stream = io.BytesIO()
                    iso.get_file_from_iso_fp(stream, **{namespace: path})
                    self.assertIn(b"vmlinuz autoinstall", stream.getvalue())
                stream = io.BytesIO()
                iso.get_file_from_iso_fp(stream, **{namespace: "/autoinstall.yaml"})
                self.assertEqual(json.loads(stream.getvalue())["autoinstall"]["version"], 1)
            stream = io.BytesIO()
            iso.get_file_from_iso_fp(stream, rr_path="/md5sum.txt")
            for line in stream.getvalue().decode().splitlines():
                digest, path = line.split()
                content = io.BytesIO()
                iso.get_file_from_iso_fp(content, rr_path=path[1:])
                self.assertEqual(hashlib.md5(content.getvalue()).hexdigest(), digest)
            for path in ("/payload", "/efi.img"):
                stream = io.BytesIO()
                iso.get_file_from_iso_fp(stream, rr_path=path)
                self.assertEqual(stream.getvalue(), self.original[path])
            self.assertEqual(iso.eltorito_boot_catalog.sections[0].platform_id, 0xEF)
        finally:
            iso.close()
        self.assertTrue(self.source.exists())

    def test_refuses_to_overwrite_source_or_existing_destination(self):
        with self.assertRaisesRegex(ValueError, "destination must be a new file"):
            BUILDER.build_iso(self.source, self.source, self.configuration)
        self.destination.write_bytes(b"existing")
        with self.assertRaises(ValueError):
            BUILDER.build_iso(self.source, self.destination, self.configuration)
        self.assertEqual(self.destination.read_bytes(), b"existing")

    def test_rejects_invalid_autoinstall_before_writing(self):
        self.configuration.write_text('{"autoinstall": {"version": 2}}')
        with self.assertRaisesRegex(ValueError, "version 1"):
            BUILDER.build_iso(self.source, self.destination, self.configuration)
        self.assertFalse(self.destination.exists())


if __name__ == "__main__":
    unittest.main()
