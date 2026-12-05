# Sharing an Intel Arc GPU with virtual machines (SR-IOV)

This page describes the optional build path that lets a yggdrasil machine split an Intel Arc GPU
into virtual functions (VFs), which KVM guests can then use as their own GPU devices. It is for
people deliberately experimenting with GPU virtualization on Intel Arc. After reading it you can
enable the path, check after boot that the VFs exist, and tell a configuration problem from a
hardware or firmware one.

## What this does and does not promise

SR-IOV lets one physical PCIe device (the physical function, or PF) present several virtual
functions, each of which can be handed to a virtual machine. This path covers the host side only.
It does not guarantee that any particular guest operating system will load a graphics driver for
the VF.

By default yggdrasil uses the stock `i915` driver that ships in the kernel. Enable this path only
if you are deliberately testing the out-of-tree `i915-sriov-dkms` driver branch for Intel GPU
virtualization.

When enabled, the build:

- appends the kernel arguments Intel Arc SR-IOV needs
- installs a pinned release of the out-of-tree `i915-sriov-dkms` package into the live image
- creates the Intel Arc VFs at boot with a dedicated systemd service
- optionally binds those VFs to `vfio-pci` so they can be assigned to guests

## Enabling it

Set these values in your `ygg.local.toml`:

```toml
enable_intel_arc_sriov = true
intel_arc_sriov_release = "2026.03.05"
intel_arc_sriov_vf_count = 7
intel_arc_sriov_pf_pci = ""
intel_arc_sriov_device_id = "0x56a0"
intel_arc_sriov_bind_vfs = "vfio-pci"
```

If you use an env file of `YGG_*` variables instead, the equivalent is:

```bash
YGG_ENABLE_INTEL_ARC_SRIOV="true"
YGG_INTEL_ARC_SRIOV_RELEASE="2026.03.05"
YGG_INTEL_ARC_SRIOV_VF_COUNT="7"
YGG_INTEL_ARC_SRIOV_PF_PCI=""
YGG_INTEL_ARC_SRIOV_DEVICE_ID="0x56a0"
YGG_INTEL_ARC_SRIOV_BIND_VFS="vfio-pci"
```

A few notes on the values:

- Leave `intel_arc_sriov_pf_pci` empty and the boot service finds the PF by itself. Set it, for
  example to `0000:83:00.0`, if you want to pin the machine to a known Arc PF.
- `intel_arc_sriov_device_id` defaults to `0x56a0`, which is the Intel Arc A770.
- `intel_arc_sriov_bind_vfs = "vfio-pci"` is the right default for a KVM host.

## Kernel arguments

With SR-IOV enabled, the build appends:

```text
intel_iommu=on iommu=pt i915.max_vfs=<vf-count> module_blacklist=xe
```

The base build already appends this, whether or not SR-IOV is enabled:

```text
i915.enable_guc=3
```

## What happens at boot

The image installs and enables:

- `ygg-intel-arc-sriov.service`
- `/usr/local/sbin/ygg-intel-arc-sriov`
- `/etc/default/ygg-intel-arc-sriov`

The service:

1. finds the Intel Arc PF, unless one is configured explicitly
2. resets `sriov_numvfs`
3. creates the requested number of VFs
4. binds the VFs to `vfio-pci`, if configured

## Firmware settings to check first

Before blaming Linux, check that the firmware (BIOS or UEFI) exposes the PF correctly:

- `Above 4G Decoding = Enabled`
- `Re-Size BAR Support = Enabled`
- `SR-IOV Support = Enabled`
- `IOMMU = Enabled`

If the GPU still comes up without `sriov_numvfs`, the service logs the PCIe state it sees,
including `LnkSta`, `BAR 2`, `Physical Resizable BAR` and `Single Root I/O Virtualization`. That
is the quickest way to tell apart a bug in Linux or the service, firmware settings that did not
take effect, and a GPU, slot or platform that is still not exposing SR-IOV.

## Checking the result after boot

Check the PF and VF state:

```bash
lspci -nnk | grep -A3 -E 'VGA|Display|Intel'
systemctl status ygg-intel-arc-sriov.service
journalctl -u ygg-intel-arc-sriov.service -b
```

If you know the PF address, check VF creation directly:

```bash
cat /sys/bus/pci/devices/0000:83:00.0/sriov_numvfs
ls -l /sys/bus/pci/devices/0000:83:00.0/virtfn*
```

If the service fails with:

```text
PF 0000:83:00.0 does not expose sriov_numvfs
```

then look at the device's capabilities:

```bash
lspci -s 83:00.0 -vv | egrep 'LnkSta|BAR 2|Resizable BAR|SR-IOV'
```

How to read the output:

- An active `Physical Resizable BAR` is necessary, but not sufficient.
- A missing `SR-IOV` capability means Linux cannot create VFs for that PF.
- A degraded PCIe link, such as `Width x1`, points at a hardware path problem. Fix it before
  going further with guests.

If binding to `vfio-pci` is enabled, check it with:

```bash
lspci -nnk -d 8086:56a0
lspci -nnk | grep -A3 vfio-pci
```

## Limits

This path assumes the out-of-tree Intel Arc SR-IOV DKMS branch works on your kernel. That is a
host prerequisite only. Guest support is a separate question; for macOS guests especially, treat
a working host build as the first milestone, not a guarantee of graphics in the guest.

Also keep in mind:

- Intel does not officially support SR-IOV on the Arc A-Series.
- The `i915-sriov-dkms` route is an out-of-tree community project.
- Success on one combination of board, slot and firmware does not imply success on another.

## See also

- [How the image build works](build-system.md), including how settings reach the image
- [CHANGELOG.md](../CHANGELOG.md) for the current kernel pin, which the DKMS module must build
  against
