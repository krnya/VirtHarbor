# VirtHarbor

VirtHarbor is a native macOS app for managing virtual machines on remote QEMU/KVM hosts. It connects to libvirt over SSH and opens SPICE and VNC consoles directly in the VM library.

- Save SSH profiles and switch between hosts.
- Create VMs from an ISO, change hardware settings, and manage disks and snapshots.
- Start, pause, restart, clone, and shut down guests.
- View guest screenshots and open an interactive console through an SSH tunnel.

## Install

Open the repository’s **Releases** tab and download the disk image for your Mac.

| Mac | Disk image |
| --- | --- |
| Apple Silicon | `VirtHarbor-arm64.dmg` |
| Intel | `VirtHarbor-x86_64.dmg` |

VirtHarbor requires macOS 14 or later. Open the disk image and drag `VirtHarbor.app` into **Applications**. The automated builds use ad hoc signing. If Gatekeeper blocks a build you trust, check **System Settings → Privacy & Security** for **Open Anyway**.

## Connect to a host

The host needs QEMU/KVM, libvirt with the `qemu:///system` connection, `virsh`, and Python 3. Use an SSH account with key-based authentication and permission to manage libvirt. VM creation uses the `default` libvirt network. For storage, VirtHarbor uses the `default` pool or an existing file-based pool targeting `/var/lib/libvirt/images`. It starts the selected pool when allocating storage. If neither exists, it defines a directory pool named `default` at that path and enables autostart. Guest consoles require SSH port forwarding, and cloning requires `virt-clone` on the host.

Verify SSH access and the VM inventory from your Mac, substituting your SSH host or alias for `kvm-host`.

```sh
ssh -o BatchMode=yes kvm-host 'python3 --version && virsh -c qemu:///system list --all'
```

In VirtHarbor, choose **Connect**, enter your host or SSH alias, then select a VM from the library. You can leave **User** and **Port** blank to use your OpenSSH configuration.

## Build from source

Use Xcode 27.2 on an Apple Silicon Mac. The Apple Silicon SPICE libraries and RoyalVNCKit sources are included in the repository. GitHub Actions builds the Intel SPICE libraries on an Intel runner before cross-compiling the app with Xcode 27.2. To build those libraries directly on an Intel Mac, run `bash Scripts/build-spice.sh` with Xcode command line tools, Python 3, Ninja, and `pkg-config` installed.

Open `VirtHarbor.xcodeproj` and run the **VirtHarbor** scheme, or build from the repository root with `xcodebuild`. To cross-compile locally, place the Intel runtime from the workflow’s `spice-x86_64` artifact under `ThirdParty/Spice/x86_64` and set `arch=x86_64`.

```sh
arch=arm64
xcodebuild build -project VirtHarbor.xcodeproj -scheme 'VirtHarbor Release' \
  -configuration Release -destination 'generic/platform=macOS' \
  ARCHS="$arch" -derivedDataPath DerivedData \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM=
```

To package that build in a disk image, run the packaging script with the same architecture.

```sh
bash Scripts/package-dmg.sh DerivedData/Build/Products/Release/VirtHarbor.app \
  "$arch" "dist/VirtHarbor-$arch.dmg"
```

## CI and releases

GitHub Actions runs the unit and UI tests on Apple Silicon and builds one disk image per architecture. Tests that require access to a libvirt host are opt-in. The disk images and test results are available under the workflow run’s **Artifacts**.

Pushing a version tag such as `v1.0.0` runs the same checks, sets the app version from the tag, and publishes both disk images and `SHA256SUMS.txt` to GitHub Releases after both builds succeed. The workflow uses GitHub’s built-in token for publishing.

## License

VirtHarbor is licensed under the GNU General Public License v2.0 only. Bundled libraries and artwork carry their own licenses. See the [GPL v2 license](LICENSE), [third-party notices](VirtHarbor/Console/ThirdPartyNotices.txt), and [Devicon license](ThirdParty/Devicon-LICENSE).
