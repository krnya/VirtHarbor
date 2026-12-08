"""VirtHarbor operations, executed as the SSH user on the libvirt host."""
import base64
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import uuid
import zlib
from xml.dom import minidom
from xml.etree import ElementTree as ET

POOL = "default"
DEFAULT_POOL_PATH = "/var/lib/libvirt/images"
ICON_NAMESPACE = "urn:virtharbor:icon"
GUEST_NAMESPACE = "urn:virtharbor:guest"
OSINFO_NAMESPACE = "http://libosinfo.org/xmlns/libvirt/domain/1.0"
UNITS = {
    "bytes": 1, "b": 1,
    "kib": 1024, "k": 1024, "kb": 1000,
    "mib": 1024**2, "m": 1024**2, "mb": 1000**2,
    "gib": 1024**3, "g": 1024**3, "gb": 1000**3,
    "tib": 1024**4, "t": 1024**4, "tb": 1000**4,
}


class HostError(ValueError):
    def __init__(self, code, detail="", cleanup_failures=()):
        super().__init__(detail or code)
        self.code = code
        self.detail = detail
        self.cleanup_failures = cleanup_failures


def vir(*args, data=None, check=True):
    result = subprocess.run(
        ["virsh", "-c", "qemu:///system", *args],
        input=data,
        capture_output=True,
        env=dict(os.environ, LC_ALL="C"),
    )
    if check and result.returncode:
        raise ValueError(result.stderr.decode(errors="replace").strip() or "virsh failed")
    return result.stdout.decode(errors="replace").strip()


def find_storage_pool():
    names = vir("pool-list", "--all", "--name").splitlines()
    if POOL in names:
        return POOL
    for name in names:
        pool = ET.fromstring(vir("pool-dumpxml", name))
        path = pool.findtext("target/path")
        if (pool.get("type") in ("dir", "fs", "netfs") and path
                and os.path.realpath(path) == os.path.realpath(DEFAULT_POOL_PATH)):
            return name
    return None


def ensure_storage_pool():
    name = find_storage_pool()
    if name is None:
        try:
            vir("pool-define-as", POOL, "dir", "--target", DEFAULT_POOL_PATH)
        except ValueError:
            # Another client may have defined the pool since the list query.
            name = find_storage_pool()
            if name is None:
                raise
        else:
            name = POOL
            vir("pool-autostart", name)

    if name not in vir("pool-list", "--name").splitlines():
        pool = ET.fromstring(vir("pool-dumpxml", name))
        build = (pool.get("type") == "dir" and pool.findtext("target/path") == DEFAULT_POOL_PATH
                 and not os.path.isdir(DEFAULT_POOL_PATH))
        try:
            vir("pool-start", name, *(["--build"] if build else []))
        except ValueError:
            if name not in vir("pool-list", "--name").splitlines():
                raise
    return name


def tag(parent, element_name, **attrs):
    return ET.SubElement(parent, element_name, attrs)


def parse_memory_mib(root):
    mem = root.find("memory")
    if mem is None or not mem.text:
        return 0
    unit = (mem.get("unit") or "KiB").lower()
    raw = int(mem.text.strip()) * UNITS.get(unit, 1024)
    return max(1, raw // (1024**2))


def disk_capacity_bytes(ident, target):
    res = subprocess.run(
        ["virsh", "-c", "qemu:///system", "domblkinfo", ident, target],
        capture_output=True,
        env=dict(os.environ, LC_ALL="C"),
    )
    if res.returncode != 0:
        return None
    for line in res.stdout.decode(errors="replace").splitlines():
        if line.lower().startswith("capacity:"):
            parts = line.split(":", 1)[1].strip().split()
            if parts and parts[0].isdigit():
                val = int(parts[0])
                if len(parts) > 1:
                    val *= UNITS.get(parts[1].lower(), 1)
                return val
    return None


def parse_domain_summary(ident, state, autostart_ids):
    xml = vir("dumpxml", ident)
    root = ET.fromstring(xml)
    name = root.findtext("name") or vir("domname", ident)
    desc = (root.findtext("description") or "").strip()
    os_info = root.find(f"./metadata/{{{OSINFO_NAMESPACE}}}libosinfo/{{{OSINFO_NAMESPACE}}}os")
    vcpu_text = root.findtext("vcpu") or "1"
    vcpus = int(vcpu_text.strip()) if vcpu_text.strip().isdigit() else 1
    memory_mib = parse_memory_mib(root)

    os_node = root.find("os")
    os_type = os_node.find("type") if os_node is not None else None
    arch = (os_type.get("arch") if os_type is not None else None) or "x86_64"
    machine = (os_type.get("machine") if os_type is not None else None) or ""
    loader_text = (os_node.findtext("loader") if os_node is not None else "") or ""
    firmware = "efi" if (
        (os_node is not None and os_node.get("firmware") == "efi")
        or any(tok in loader_text.upper() for tok in ("OVMF", "AAVMF", "EFI"))
    ) else "bios"

    # Display info
    display_kind = None
    for g in root.findall("./devices/graphics"):
        gtype = g.get("type")
        if gtype in ("spice", "vnc"):
            display_kind = gtype
            if gtype == "spice":
                break
    video_model = "virtio"
    accel3d = False
    vid = root.find("./devices/video/model")
    if vid is not None:
        video_model = vid.get("type") or "virtio"
        accel = vid.find("acceleration")
        if accel is not None and accel.get("accel3d") == "yes":
            accel3d = True

    # Disks & CD-ROMs
    disks = []
    for d in root.findall("./devices/disk"):
        device = d.get("device") or "disk"
        if device not in ("disk", "cdrom"):
            continue
        tgt = d.find("target")
        target_dev = tgt.get("dev") if tgt is not None else ""
        bus = (tgt.get("bus") if tgt is not None else None) or ""
        drv = d.find("driver")
        fmt = (drv.get("type") if drv is not None else None) or ""
        src = d.find("source")
        source_path = ""
        source_label = ""
        if src is not None:
            if src.get("file"):
                source_path = src.get("file")
                source_label = os.path.basename(source_path)
            elif src.get("volume"):
                source_path = f"{src.get('pool', POOL)}/{src.get('volume')}"
                source_label = src.get("volume")
            elif src.get("dev"):
                source_path = src.get("dev")
                source_label = os.path.basename(source_path)
        size_bytes = disk_capacity_bytes(ident, target_dev) if (device == "disk" and source_path) else None
        disks.append(dict(
            target=target_dev,
            device=device,
            bus=bus,
            format=fmt,
            sourcePath=source_path,
            sourceLabel=source_label,
            sizeBytes=size_bytes,
        ))

    # Networks
    networks = []
    for iface in root.findall("./devices/interface"):
        itype = iface.get("type") or "network"
        src = iface.find("source")
        source = ""
        if src is not None:
            source = src.get("network") or src.get("bridge") or src.get("dev") or ""
        mdl = iface.find("model")
        model = (mdl.get("type") if mdl is not None else None) or "virtio"
        mac_node = iface.find("mac")
        mac = (mac_node.get("address") if mac_node is not None else None) or ""
        networks.append(dict(type=itype, source=source, model=model, mac=mac))

    return dict(
        id=ident,
        name=name,
        state=state,
        description=desc,
        iconOverride=root.findtext(f"./metadata/{{{ICON_NAMESPACE}}}icon") or None,
        guestKind=root.findtext(f"./metadata/{{{GUEST_NAMESPACE}}}os") or None,
        osInfoID=os_info.get("id") if os_info is not None else None,
        vcpus=vcpus,
        memoryMiB=memory_mib,
        arch=arch,
        machine=machine,
        firmware=firmware,
        displayKind=display_kind,
        videoModel=video_model,
        accel3d=accel3d,
        autostart=ident in autostart_ids,
        disks=disks,
        networks=networks,
    )


def inventory():
    autostart_raw = vir("list", "--all", "--autostart", "--uuid", check=False)
    autostart_ids = set(x.strip() for x in autostart_raw.splitlines() if x.strip())
    rows = []
    for ident in vir("list", "--all", "--uuid").splitlines():
        ident = ident.strip()
        if not ident:
            continue
        state = vir("domstate", ident)
        rows.append(parse_domain_summary(ident, state, autostart_ids))
    return rows


def ppm_to_png(ppm_bytes, max_width=880):
    """Pure-stdlib P6 PPM -> PNG encoder (with fast stride downscaling for previews)."""
    if ppm_bytes.startswith(b"\x89PNG\r\n\x1a\n"):
        return ppm_bytes
    if not ppm_bytes.startswith(b"P6"):
        return None
    idx = 2
    tokens = []
    n = len(ppm_bytes)
    while len(tokens) < 3 and idx < n:
        ch = ppm_bytes[idx:idx + 1]
        if ch in b" \t\r\n":
            idx += 1
        elif ch == b"#":
            nl = ppm_bytes.find(b"\n", idx)
            idx = n if nl == -1 else nl + 1
        else:
            start = idx
            while idx < n and ppm_bytes[idx:idx + 1] not in b" \t\r\n#":
                idx += 1
            tokens.append(int(ppm_bytes[start:idx]))
    if len(tokens) < 3:
        return None
    # Skip single whitespace byte after maxval
    if idx < n and ppm_bytes[idx:idx + 1] in b" \t\r\n":
        idx += 1
    w, h, maxval = tokens
    if maxval != 255 or w <= 0 or h <= 0:
        return None
    pixels = memoryview(ppm_bytes)[idx:]
    expected = w * h * 3
    if len(pixels) < expected:
        return None

    step = max(1, (w + max_width - 1) // max_width)
    out_w = (w + step - 1) // step
    out_h = (h + step - 1) // step

    raw_rows = bytearray()
    row_stride = w * 3
    if step == 1:
        for y in range(h):
            raw_rows.append(0)
            base = y * row_stride
            raw_rows.extend(pixels[base:base + row_stride])
    else:
        for y in range(0, h, step):
            raw_rows.append(0)
            base = y * row_stride
            for x in range(0, w, step):
                off = base + x * 3
                raw_rows.extend(pixels[off:off + 3])

    def chunk(ctype, data):
        crc = zlib.crc32(ctype + data) & 0xFFFFFFFF
        return struct.pack(">I", len(data)) + ctype + data + struct.pack(">I", crc)

    ihdr = struct.pack(">IIBBBBB", out_w, out_h, 8, 2, 0, 0, 0)
    idat = zlib.compress(bytes(raw_rows), level=3)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", idat) + chunk(b"IEND", b"")


def screenshot(ident):
    if vir("domstate", ident) != "running":
        return None
    fd, path = tempfile.mkstemp(prefix="vh-shot-", suffix=".ppm")
    os.close(fd)
    try:
        vir("screenshot", ident, path)
        with open(path, "rb") as f:
            raw = f.read()
        png = ppm_to_png(raw)
        if not png:
            return None
        return base64.b64encode(png).decode("ascii")
    finally:
        try:
            os.unlink(path)
        except OSError:
            pass


def check_host_3d():
    from ctypes import CDLL
    from glob import glob
    if not glob("/dev/dri/renderD*"):
        raise HostError("missingDRM")
    try:
        CDLL("libEGL.so.1")
    except OSError as error:
        raise HostError("missingEGL", str(error)) from error


def configure_display(doc, protocol, acceleration, video_model=None):
    """Apply a user-selected display preset to an inactive definition."""
    if protocol not in ("vnc", "spice") or acceleration not in ("on", "off"):
        raise HostError("invalidDisplay")
    if acceleration == "on":
        check_host_3d()
    devices = doc.documentElement.getElementsByTagName("devices")[0]

    def children(node, name):
        return [child for child in node.childNodes if child.nodeName == name]

    def append(parent, element, **attrs):
        node = doc.createElement(element)
        for key, value in attrs.items():
            node.setAttribute(key, value)
        return parent.appendChild(node)

    displays = children(devices, "graphics")
    consoles = [g for g in displays if g.getAttribute("type") != "egl-headless"]
    videos = children(devices, "video")
    if len(consoles) > 1 or len(videos) > 1 or any(g.getAttribute("type") not in ("vnc", "spice") for g in consoles):
        raise HostError("unsupportedDisplay")
    old = consoles[0] if consoles else None
    preserve = (
        old is not None and old.getAttribute("type") == protocol
        and not old.hasAttribute("socket")
        and all(n.getAttribute("type") in ("network", "address") for n in children(old, "listen"))
    )
    if preserve:
        for node in children(old, "gl"):
            old.removeChild(node)
    else:
        graphics = append(devices, "graphics", type=protocol, autoport="yes", listen="127.0.0.1")
        if old is not None:
            for attr in ("passwd", "passwdValidTo"):
                if old.hasAttribute(attr):
                    graphics.setAttribute(attr, old.getAttribute(attr))
            devices.removeChild(old)
    egl = [g for g in displays if g.getAttribute("type") == "egl-headless"]
    if acceleration == "on":
        if not egl:
            append(devices, "graphics", type="egl-headless")
    else:
        for node in egl:
            devices.removeChild(node)

    video = videos[0] if videos else append(devices, "video")
    models = children(video, "model")
    desired_model = "virtio" if acceleration == "on" else (video_model or None)
    model = models[0] if models else append(video, "model", type=desired_model or "virtio")
    if desired_model and model.getAttribute("type") != desired_model:
        replacement = doc.createElement("model")
        replacement.setAttribute("type", desired_model)
        video.replaceChild(replacement, model)
        model = replacement
    for node in children(model, "acceleration"):
        if node.hasAttribute("accel3d"):
            node.removeAttribute("accel3d")
        if not node.hasAttributes():
            model.removeChild(node)
    if acceleration == "on":
        accel = children(model, "acceleration")
        (accel[0] if accel else append(model, "acceleration")).setAttribute("accel3d", "yes")


def endpoint(name):
    root = ET.fromstring(vir("dumpxml", "--security-info", name))
    for graphics in root.findall("./devices/graphics"):
        kind = graphics.get("type")
        if kind not in ("spice", "vnc"):
            continue
        listen = graphics.find("listen")
        address = graphics.get("listen") or (listen.get("address") if listen is not None else None)
        port = int(graphics.get("port", "-1"))
        if 0 < port <= 65535:
            if address in (None, "0.0.0.0"):
                address = "127.0.0.1"
            elif address == "::":
                address = "::1"
            return dict(kind=kind, host=address, port=port, password=graphics.get("passwd"))
    raise HostError("missingConsole")


def list_isos():
    pool = find_storage_pool()
    if pool is None:
        return []
    vir("pool-refresh", pool, check=False)
    raw = vir("vol-list", pool, "--details", check=False)
    items = []
    for line in raw.splitlines()[2:]:
        line = line.strip()
        if not line:
            continue
        parts = re.split(r"\s{2,}", line)
        if len(parts) >= 2 and parts[0].lower().endswith(".iso"):
            items.append(dict(name=parts[0], path=parts[1], size=parts[3] if len(parts) > 3 else ""))
    return items


def upload_iso_volume(filename, image_size):
    pool = ensure_storage_pool()
    safe = re.sub(r"[^A-Za-z0-9._-]+", "_", os.path.basename(filename)) or "image.iso"
    if not safe.lower().endswith(".iso"):
        safe += ".iso"
    vol_name = f"{uuid.uuid4().hex[:8]}-{safe}"
    with tempfile.NamedTemporaryFile() as staging:
        shutil.copyfileobj(sys.stdin.buffer, staging, 1024 * 1024)
        staging.flush()
        size = staging.tell()
        if not size or size != int(image_size):
            raise HostError("incompleteUpload")
        vir("vol-create-as", pool, vol_name, str(size), "--format", "raw")
        try:
            vir("vol-upload", vol_name, staging.name, "--pool", pool)
        except Exception:
            vir("vol-delete", vol_name, "--pool", pool, check=False)
            raise
    return vol_name


def set_volume_source(device, pool, volume):
    # File paths let virt-aa-helper include the images in the guest profile.
    info = ET.fromstring(vir("vol-dumpxml", volume, "--pool", pool))
    path = info.findtext("target/path")
    if info.get("type") == "file" and path and os.path.isabs(path):
        device.set("type", "file")
        tag(device, "source", file=path)
    else:
        tag(device, "source", pool=pool, volume=volume)


def create(spec):
    # spec: [name, cpu, memoryMiB, capacityGiB, imageSizeOrZero, protocol, accel, osKind, existingIsoOrEmpty]
    name, cpu, memory, capacity, image_size = spec[:5]
    protocol = spec[5] if len(spec) > 5 else "spice"
    accel = spec[6] if len(spec) > 6 else "off"
    os_kind = spec[7] if len(spec) > 7 else "linux"
    existing_iso = spec[8] if len(spec) > 8 else ""
    if accel == "on":
        check_host_3d()
    key = str(uuid.uuid4())
    volumes = []
    disk = key + ".qcow2"
    iso_vol = None
    vir("net-dumpxml", "default")
    pool = ensure_storage_pool()
    try:
        img_bytes = int(image_size)
        if img_bytes > 0:
            iso_name = key + ".iso"
            with tempfile.NamedTemporaryFile() as staging:
                shutil.copyfileobj(sys.stdin.buffer, staging, 1024 * 1024)
                staging.flush()
                size = staging.tell()
                if not size or size != img_bytes:
                    raise HostError("incompleteUpload")
                vir("vol-create-as", pool, iso_name, str(size), "--format", "raw")
                volumes.append(iso_name)
                vir("vol-upload", iso_name, staging.name, "--pool", pool)
            iso_vol = iso_name
        elif existing_iso:
            iso_vol = existing_iso

        vir("vol-create-as", pool, disk, capacity + "GiB", "--format", "qcow2")
        volumes.append(disk)
        caps = ET.fromstring(vir("domcapabilities", "--virttype", "kvm"))
        arch = caps.findtext("arch") or "x86_64"

        root = ET.Element("domain", type="kvm")
        tag(root, "name").text = name
        tag(root, "uuid").text = key
        tag(tag(root, "metadata"), f"{{{GUEST_NAMESPACE}}}os").text = os_kind
        tag(root, "memory", unit="MiB").text = memory
        tag(root, "vcpu").text = cpu

        os_attrs = {}
        if arch == "aarch64" or os_kind == "windows":
            os_attrs["firmware"] = "efi"
        boot = tag(root, "os", **os_attrs)
        type_attrs = {"arch": arch}
        if arch == "x86_64":
            type_attrs["machine"] = "q35"
        tag(boot, "type", **type_attrs).text = "hvm"
        tag(boot, "boot", dev="hd")
        tag(boot, "boot", dev="cdrom")

        features = tag(root, "features")
        tag(features, "acpi")
        tag(features, "apic")
        if os_kind == "windows":
            hv = tag(features, "hyperv", mode="custom")
            tag(hv, "relaxed", state="on")
            tag(hv, "vapic", state="on")
            tag(hv, "spinlocks", state="on", retries="8191")
            tag(root, "clock", offset="localtime")
        else:
            tag(root, "clock", offset="utc")

        devices = tag(root, "devices")
        # Primary disk
        disk_bus = "sata" if os_kind == "windows" else "virtio"
        disk_dev = "sda" if disk_bus == "sata" else "vda"
        drive = tag(devices, "disk", type="volume", device="disk")
        ET.SubElement(drive, "driver", name="qemu", type="qcow2")
        set_volume_source(drive, pool, disk)
        tag(drive, "target", dev=disk_dev, bus=disk_bus)

        # CD/DVD drive (always present so user can mount/eject ISOs anytime like UTM)
        cd_bus = "sata" if arch == "x86_64" else "scsi"
        cd_dev = "sdb" if disk_dev == "sda" else "sda"
        cd = tag(devices, "disk", type="volume" if iso_vol else "file", device="cdrom")
        ET.SubElement(cd, "driver", name="qemu", type="raw")
        if iso_vol:
            set_volume_source(cd, pool, iso_vol)
        tag(cd, "target", dev=cd_dev, bus=cd_bus)
        tag(cd, "readonly")

        if cd_bus == "scsi":
            tag(devices, "controller", type="scsi", model="virtio-scsi")

        # USB tablet for seamless absolute cursor
        tag(devices, "input", type="tablet", bus="usb")

        # Network
        nic = tag(devices, "interface", type="network")
        tag(nic, "source", network="default")
        tag(nic, "model", type="e1000e" if os_kind == "windows" else "virtio")

        # SPICE agent channel for clipboard & auto-resize
        if protocol == "spice":
            ch = tag(devices, "channel", type="spicevmc")
            tag(ch, "target", type="virtio", name="com.redhat.spice.0")

        doc = minidom.parseString(ET.tostring(root))
        configure_display(doc, protocol, accel)
        vir("define", "/dev/stdin", "--validate", data=doc.toxml(encoding="utf-8"))
    except BaseException as cause:
        failures = []
        for volume in reversed(volumes):
            try:
                vir("vol-delete", volume, "--pool", pool)
            except Exception as error:
                failures.append(f"{volume}: {error}")
        if failures:
            code, detail = (cause.code, cause.detail) if isinstance(cause, HostError) else ("diagnostic", str(cause))
            raise HostError(code, detail, failures) from cause
        raise
    return key


def configure(ident, payload_json):
    cfg = json.loads(payload_json)
    state = vir("domstate", ident)
    running = state != "shut off"

    if "iconOverride" in cfg:
        icon = ET.Element("icon")
        icon.text = cfg["iconOverride"]
        flags = ["--config", "--live"] if running else ["--config"]
        vir("metadata", ident, "--uri", ICON_NAMESPACE, "--key", "virtharbor",
            "--set", ET.tostring(icon, encoding="unicode"), *flags)

    if "autostart" in cfg:
        if cfg["autostart"]:
            vir("autostart", ident)
        else:
            vir("autostart", "--disable", ident)

    if "description" in cfg:
        vir("desc", ident, "--config", "--new-desc", cfg["description"], check=False)
        if running:
            vir("desc", ident, "--live", "--new-desc", cfg["description"], check=False)

    needs_offline = any(k in cfg for k in ("vcpus", "memoryMiB", "displayKind", "videoModel", "accel3d", "networkModel"))
    if not needs_offline:
        return

    if running:
        raise HostError("hardwareRequiresShutdown")

    xml = vir("dumpxml", "--inactive", "--security-info", ident)
    doc = minidom.parseString(xml)
    nodes = {n.tagName: n for n in doc.documentElement.childNodes if n.nodeType == n.ELEMENT_NODE}

    if "vcpus" in cfg:
        vcpus = max(1, int(cfg["vcpus"]))
        cpu_node = nodes["vcpu"]
        if cpu_node.hasAttribute("current"):
            cpu_node.removeAttribute("current")
        cpu_node.firstChild.data = str(vcpus)
        # Keep simple CPU topology in sync (important for Windows guests!)
        for topo in doc.getElementsByTagName("topology"):
            topo.setAttribute("sockets", "1")
            if topo.hasAttribute("dies"):
                topo.setAttribute("dies", "1")
            if topo.hasAttribute("clusters"):
                topo.setAttribute("clusters", "1")
            topo.setAttribute("cores", str(vcpus))
            topo.setAttribute("threads", "1")

    if "memoryMiB" in cfg:
        mem_mib = max(256, int(cfg["memoryMiB"]))
        for node in [nodes.get("memory"), nodes.get("currentMemory")]:
            if node is not None:
                node.setAttribute("unit", "MiB")
                node.firstChild.data = str(mem_mib)

    if "displayKind" in cfg and cfg["displayKind"] in ("spice", "vnc"):
        accel = "on" if cfg.get("accel3d") else "off"
        configure_display(doc, cfg["displayKind"], accel, cfg.get("videoModel"))

    if "networkModel" in cfg and cfg["networkModel"]:
        devices = doc.documentElement.getElementsByTagName("devices")[0]
        for child in devices.childNodes:
            if child.nodeName == "interface":
                models = [c for c in child.childNodes if c.nodeName == "model"]
                if models:
                    models[0].setAttribute("type", cfg["networkModel"])
                else:
                    m = doc.createElement("model")
                    m.setAttribute("type", cfg["networkModel"])
                    child.appendChild(m)
                break

    vir("define", "/dev/stdin", "--validate", data=doc.toxml(encoding="utf-8"))


def cdrom_change(ident, target, source_path=None):
    running = vir("domstate", ident) != "shut off"
    flags = ["--live", "--config"] if running else ["--config"]
    if source_path is None:
        vir("change-media", ident, target, "--eject", *flags)
    else:
        # Resolve pool volume name to absolute path if needed
        if not source_path.startswith("/"):
            source_path = vir("vol-path", source_path, "--pool", ensure_storage_pool())
        vir("change-media", ident, target, source_path, "--update", "--force", *flags)


def guest_os(ident):
    response = vir("qemu-agent-command", ident, '{"execute":"guest-get-osinfo"}', "--timeout", "2", check=False)
    if not response:
        return None
    info = json.loads(response).get("return", {})
    return " ".join(info.get(key, "") for key in ("id", "name", "id-like")) or None


def disk_add(ident, size_gib, bus="virtio"):
    if vir("domstate", ident) != "shut off":
        raise HostError("addDiskRequiresShutdown")
    root = ET.fromstring(vir("dumpxml", "--inactive", "--security-info", ident))
    used = {t.get("dev") for t in root.findall("./devices/disk/target") if t.get("dev")}
    prefix = "vd" if bus == "virtio" else "sd"
    chosen = None
    for ch in "abcdefghijklmnopqrstuvwxyz":
        cand = prefix + ch
        if cand not in used:
            chosen = cand
            break
    if not chosen:
        raise HostError("noFreeDiskSlot")
    pool = ensure_storage_pool()
    vol_name = f"{ident}-{chosen}-{uuid.uuid4().hex[:6]}.qcow2"
    vir("vol-create-as", pool, vol_name, f"{int(size_gib)}GiB", "--format", "qcow2")
    try:
        vol_path = vir("vol-path", vol_name, "--pool", pool)
        vir("attach-disk", ident, vol_path, chosen, "--driver", "qemu", "--subdriver", "qcow2",
            "--targetbus", bus, "--persistent")
    except Exception:
        vir("vol-delete", vol_name, "--pool", pool, check=False)
        raise


def disk_remove(ident, target, delete_volume):
    if vir("domstate", ident) != "shut off":
        raise HostError("removeDiskRequiresShutdown")
    root = ET.fromstring(vir("dumpxml", "--inactive", "--security-info", ident))
    src_path = None
    src_vol = None
    for d in root.findall("./devices/disk"):
        t = d.find("target")
        if t is not None and t.get("dev") == target:
            src = d.find("source")
            if src is not None:
                src_path = src.get("file")
                if src.get("volume"):
                    src_vol = (src.get("pool", POOL), src.get("volume"))
            break
    vir("detach-disk", ident, target, "--persistent")
    if delete_volume == "1":
        if src_vol:
            vir("vol-delete", src_vol[1], "--pool", src_vol[0], check=False)
        elif src_path and os.path.exists(src_path):
            vir("vol-delete", src_path, check=False)


def delete_vm(ident, delete_storage):
    if vir("domstate", ident) != "shut off":
        vir("destroy", ident)
    root = ET.fromstring(vir("dumpxml", "--inactive", ident))
    storage_targets = []
    if delete_storage == "1":
        for d in root.findall("./devices/disk"):
            if d.get("device") != "disk":
                continue
            src = d.find("source")
            if src is not None:
                if src.get("volume"):
                    storage_targets.append(("vol", src.get("pool", POOL), src.get("volume")))
                elif src.get("file"):
                    storage_targets.append(("file", src.get("file")))
    res = subprocess.run(
        ["virsh", "-c", "qemu:///system", "undefine", ident, "--nvram", "--snapshots-metadata"],
        capture_output=True, env=dict(os.environ, LC_ALL="C"),
    )
    if res.returncode != 0:
        vir("undefine", ident)
    for item in storage_targets:
        if item[0] == "vol":
            vir("vol-delete", item[2], "--pool", item[1], check=False)
        else:
            vir("vol-delete", item[1], check=False)


def clone_vm(ident, new_name):
    if vir("domstate", ident) != "shut off":
        raise HostError("cloneRequiresShutdown")
    if shutil.which("virt-clone"):
        res = subprocess.run(
            ["virt-clone", "--connect", "qemu:///system", "--original", ident, "--name", new_name, "--auto-clone"],
            capture_output=True, env=dict(os.environ, LC_ALL="C"),
        )
        if res.returncode != 0:
            raise ValueError(res.stderr.decode(errors="replace").strip() or "virt-clone failed")
        return vir("domuuid", new_name)
    raise HostError("missingVirtClone")


def rename_vm(ident, new_name):
    if vir("domstate", ident) != "shut off":
        raise HostError("renameRequiresShutdown")
    vir("domrename", ident, new_name)


def list_snapshots(ident):
    raw = vir("snapshot-list", ident, "--name", check=False)
    items = []
    for name in raw.splitlines():
        name = name.strip()
        if not name:
            continue
        xml = vir("snapshot-dumpxml", ident, name, check=False)
        created = 0
        state = ""
        desc = ""
        if xml:
            try:
                root = ET.fromstring(xml)
                created = int(root.findtext("creationTime") or "0")
                state = root.findtext("state") or ""
                desc = (root.findtext("description") or "").strip()
            except Exception:
                pass
        items.append(dict(name=name, createdAt=created, state=state, description=desc))
    items.sort(key=lambda x: x["createdAt"], reverse=True)
    return items


def send_keys(ident, keys):
    if not keys or any(not re.fullmatch(r"KEY_[A-Z0-9_]+", k) for k in keys):
        raise HostError("invalidKeyCombination")
    vir("send-key", ident, *keys)


def hardware_legacy(name, values):
    xml = vir("dumpxml", "--inactive", "--security-info", name)
    root = ET.fromstring(xml)
    if not values:
        vcpu = int((root.findtext("vcpu") or "1").strip())
        return [vcpu, parse_memory_mib(root)]
    payload = dict(vcpus=int(values[0]), memoryMiB=int(values[1]))
    if len(values) > 2:
        payload["displayKind"] = values[2]
        payload["accel3d"] = (values[3] == "on") if len(values) > 3 else False
    configure(name, json.dumps(payload))


def run(op, args):
    if op == "list":
        return inventory()
    if op == "screenshot":
        return screenshot(args[0])
    if op == "create":
        return create(args)
    if op == "configure":
        return configure(args[0], args[1])
    if op == "hardware":
        return hardware_legacy(args[0], args[1:])
    if op in ("start", "shutdown", "destroy", "reboot", "reset", "suspend", "resume"):
        vir(op, args[0])
        return None
    if op == "display":
        return endpoint(args[0])
    if op == "isos":
        return list_isos()
    if op == "guest_os":
        return guest_os(args[0])
    if op == "iso_upload":
        return upload_iso_volume(args[0], args[1])
    if op == "cdrom_eject":
        cdrom_change(args[0], args[1], None)
        return None
    if op == "cdrom_insert":
        cdrom_change(args[0], args[1], args[2])
        return None
    if op == "cdrom_upload":
        vol = upload_iso_volume(args[2], args[3])
        cdrom_change(args[0], args[1], vol)
        return vol
    if op == "disk_add":
        disk_add(args[0], args[1], args[2] if len(args) > 2 else "virtio")
        return None
    if op == "disk_remove":
        disk_remove(args[0], args[1], args[2] if len(args) > 2 else "0")
        return None
    if op == "delete":
        delete_vm(args[0], args[1] if len(args) > 1 else "0")
        return None
    if op == "clone":
        return clone_vm(args[0], args[1])
    if op == "rename":
        rename_vm(args[0], args[1])
        return None
    if op == "snapshots":
        return list_snapshots(args[0])
    if op == "snapshot_create":
        vir("snapshot-create-as", args[0], args[1], "--description", args[2] if len(args) > 2 else "")
        return None
    if op == "snapshot_revert":
        vir("snapshot-revert", args[0], args[1])
        return None
    if op == "snapshot_delete":
        vir("snapshot-delete", args[0], args[1])
        return None
    if op == "sendkey":
        send_keys(args[0], args[1:])
        return None
    raise HostError("unknownOperation", op)


if __name__ == "__main__":
    try:
        print(json.dumps(run(sys.argv[1], sys.argv[2:])))
    except HostError as error:
        # The macOS client translates these codes using its own language settings.
        print(json.dumps(dict(code=error.code, detail=error.detail, cleanupFailures=error.cleanup_failures)))
        sys.exit(1)
    except Exception as error:
        sys.exit(str(error))
