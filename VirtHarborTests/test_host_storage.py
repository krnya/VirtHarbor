import sys
import unittest
from pathlib import Path
from unittest.mock import patch
from xml.etree import ElementTree as ET

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "VirtHarbor"))
import host


class ExistingPoolTests(unittest.TestCase):
    def setUp(self):
        self.active = True
        self.commands = []

    def vir(self, command, *args, **kwargs):
        self.commands.append((command, *args))
        if command == "pool-list":
            return "images" if self.active or "--all" in args else ""
        if command == "pool-dumpxml":
            self.assertEqual(args, ("images",))
            return '<pool type="dir"><target><path>/var/lib/libvirt/images/</path></target></pool>'
        if command == "pool-define-as":
            self.fail("attempted to redefine an existing pool")
        if command == "pool-start":
            self.assertEqual(args[0], "images")
            self.active = True
        if command == "domcapabilities":
            return "<domainCapabilities><arch>x86_64</arch></domainCapabilities>"
        if command == "vol-dumpxml":
            self.assertEqual(args[1:], ("--pool", "images"))
            return f'<volume type="file"><target><path>/var/lib/libvirt/images/{args[0]}</path></target></volume>'
        if command == "define":
            sources = ET.fromstring(kwargs["data"]).findall("./devices/disk/source")
            disk_name = next(cmd[2] for cmd in self.commands if cmd[0] == "vol-create-as")
            self.assertEqual([source.get("file") for source in sources],
                             [f"/var/lib/libvirt/images/{disk_name}", "/var/lib/libvirt/images/os.iso"])
        return ""

    def test_create_in_existing_pool(self):
        for active in (True, False):
            with self.subTest(active=active), patch.object(host, "vir", self.vir):
                self.active = active
                self.commands.clear()
                host.create(["guest", "1", "1024", "8", "0", "spice", "off", "linux", "os.iso"])
                self.assertEqual(sum(cmd[0] == "pool-start" for cmd in self.commands), int(not active))
                self.assertTrue(any(cmd[:2] == ("vol-create-as", "images") for cmd in self.commands))

    def test_list_images_in_existing_pool(self):
        with patch.object(host, "vir", self.vir):
            host.list_isos()
        self.assertIn(("vol-list", "images", "--details"), self.commands)

    def test_change_media_replaces_the_current_disk(self):
        with patch.object(host, "vir", return_value="running") as vir:
            host.cdrom_change("guest", "sdb", "/var/lib/libvirt/images/tools.iso")
        vir.assert_called_with(
            "change-media", "guest", "sdb", "/var/lib/libvirt/images/tools.iso",
            "--update", "--force", "--live", "--config",
        )

    def test_inventory_reads_guest_metadata(self):
        xml = f"""<domain><name>Guest</name><metadata>
            <guest:os xmlns:guest="{host.GUEST_NAMESPACE}">linux</guest:os>
            <info:libosinfo xmlns:info="{host.OSINFO_NAMESPACE}">
                <info:os id="http://debian.org/debian/13"/>
            </info:libosinfo>
        </metadata></domain>"""
        with patch.object(host, "vir", return_value=xml):
            machine = host.parse_domain_summary("guest", "running", set())
        self.assertEqual(machine["guestKind"], "linux")
        self.assertEqual(machine["osInfoID"], "http://debian.org/debian/13")
