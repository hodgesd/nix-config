# hp-mini — the Proxmox host

`hp-mini` is the hypervisor under every homelab VM. It runs stock Proxmox
VE and **nothing on it is managed by this flake**: what follows was set by
hand, and this page is the only record of it. Recorded 2026-11-29; update
it when you change something on the host.

## Access

| Path | How |
|---|---|
| SSH | `ssh root@hypervisor` (Tailscale SSH) |
| Web UI | `https://hypervisor.jaguar-duckbill.ts.net:8006` — self-signed certificate, so the browser warns |
| LAN address | `192.168.1.50` (static) |
| Console | keyboard and monitor on the box |

The names differ: the tailnet node is `hypervisor`, the Proxmox node and
shell prompt are `pve`, and the docs and Gatus call it `hp-mini`.

## Hardware and software

- HP ProDesk 600 G4 DM, Intel i5-8500T, 32 GB RAM
- One 238.5 GB disk (`sda`), LVM; no redundancy
- Intel I219-LM network card (see [Network](#network))
- Proxmox VE 9.2.2
- APT: the `pve-enterprise` and `ceph` sources are disabled
  (`Enabled: false`); updates come from `download.proxmox.com`
- Tailscale 1.104.7 from its own APT source, with Tailscale SSH on,
  hostname `hypervisor`, no advertised routes, no tags

## VMs

| VMID | Name | vCPU | RAM | Disk | Managed by |
|---|---|---|---|---|---|
| 100 | `nixos-infra` | 4 | 12 GB | 55 GB | this repo ([NIXOS-INFRA.md](NIXOS-INFRA.md)) |
| 101 | `t3-code` | 4 | 12 GB, balloons to 8 | 64 GB | this repo (`hosts/nixos/t3-code/`) |
| 102 | `cmy` | 2 | 4 GB | 20 GB | not this repo |

All three: machine `q35`, UEFI (OVMF) with an EFI disk, CPU type `host`,
SCSI controller `virtio-scsi-single`, disk on `local-lvm` with discard,
IO thread and SSD emulation, VirtIO network on `vmbr0`, QEMU guest agent
on, **start at boot** on. VMs 101 and 102 have Secure Boot keys not
pre-enrolled (`pre-enrolled-keys=0`).

28 GB of the 32 GB is assigned to VMs, so there is little room for
another.

## Storage

| Storage | What | Size |
|---|---|---|
| `local` | `/var/lib/vz` on the root volume: ISOs, templates | 69 GB |
| `local-lvm` | thin pool `pve/data`: VM disks and snapshots | 141 GB |
| `unas-vm-backups` | SMB share `VMBackups` on the NAS (`192.168.1.142`): VM backups only | NAS |

**Watch the thin pool.** The virtual disks add up to 139 GB of its
141 GB, so there is no room to grow another one, snapshots can fill it,
and a full pool means write errors in every VM. On 2026-11-29 six old snapshots had it at 97.6%; deleting
them brought it to 61%. Nothing alerts on this. Check on `hp-mini`:

```bash
lvs -o lv_name,data_percent pve/data
for i in 100 101 102; do echo "-- $i"; qm listsnapshot $i; done
```

A snapshot is for the hour around a risky change, not a backup. Delete it
once the change is verified (`qm delsnapshot <vmid> <name>`), and leave
"Include RAM" off unless you need it.

## Backups

Proxmox job (Datacenter → Backup), set up 2026-11-29:

| Setting | Value |
|---|---|
| Schedule | `sun 04:30` (after the 03:30 `nixos-infra` file mirror) |
| Guests | all |
| Mode / compression | snapshot / zstd |
| Destination | `unas-vm-backups` |
| Retention | keep last 4 |
| First run | 2026-11-29, 10 min, `TASK OK`: 8.9 GB (100), 31.7 GB (101), 0.9 GB (102) |

Four copies at that size come to about 170 GB on the NAS.

The NAS side is a shared drive `VMBackups` (SMB Trash off, so pruned
backups free their space; no NAS snapshots) and a Basic user
`pve backup` whose only access is Editor on that drive. Its file-service
password is in the password manager; Proxmox keeps its copy under
`/etc/pve/priv/`.

Why a separate drive: a VM image holds that VM's keys and logins, so the
accounts that write to `Backups` (Home Assistant, `nixos-infra`) must not
be able to read it.

Proxmox mails each result to root's address (target `mail-to-root`);
whether that mail reaches you is unverified. **Nothing else alerts if this
job fails or stops running.** Check now and then that the newest files are
recent, on `hp-mini`:

```bash
pvesm list unas-vm-backups
```

Disable: Datacenter → Backup → the job → Edit → untick Enable.

**Restore one VM:** Datacenter → storage `unas-vm-backups` → Backups →
pick the archive → Restore (same or new VMID) → start it. Restoring over
an existing VMID replaces that VM's disk.

## Network

`/etc/network/interfaces`, without its comments:

```
auto lo
iface lo inet loopback

iface nic0 inet manual
        post-up /usr/sbin/ethtool -K nic0 tso off gso off
        post-up /usr/sbin/ethtool --set-eee nic0 eee off

auto vmbr0
iface vmbr0 inet static
        address 192.168.1.50/24
        gateway 192.168.1.1
        bridge-ports nic0
        bridge-stp off
        bridge-fd 0

source /etc/network/interfaces.d/*
```

**Keep the two `post-up` lines.** They work around the e1000e "Detected
Hardware Unit Hang": on 2026-08-08 the card wedged for hours, so every VM
went dark while the interface still reported up. Segmentation offload is
the documented trigger. No hang has been logged since. Verify:

```bash
ethtool -k nic0 | grep segmentation-offload        # tso and gso: off
journalctl -k | grep -ci 'hardware unit hang'      # this boot: 0
```

## Rebuilding the host

If the disk or the box dies:

1. Install Proxmox VE (node name `pve`) and set the static address above.
2. Restore `/etc/network/interfaces`. Check the interface name with
   `ip link`; use it in place of `nic0` if the installer chose another.
3. Disable the enterprise and Ceph APT sources.
4. Install Tailscale, then `tailscale up --ssh --hostname=hypervisor`.
5. Add the `unas-vm-backups` storage (Datacenter → Storage → Add →
   SMB/CIFS; content: Backup).
6. Restore each VM from its newest archive. Without one, create the VM
   from the table above, then follow the "From scratch" drill in
   [NIXOS-INFRA.md](NIXOS-INFRA.md#restore-drills) for `nixos-infra`.
   For `t3-code`: install NixOS 26.05, copy the new
   `hardware-configuration.nix` into `hosts/nixos/t3-code/` if the disk
   UUIDs changed, run `sudo nixos-rebuild switch --flake .#t3-code` from a
   clone of this repo, then follow the one-time setup comment in
   `hosts/nixos/t3-code/default.nix`. `cmy` has no rebuild path here.
7. Recreate the backup job.
8. Update the `hp-mini` ping address in
   `hosts/nixos/nixos-infra/gatus.nix` if the tailnet IP changed.

Gatus only pings this host. It does not watch disk space, the thin pool
or the backup job, and because it runs on VM 100, a dead `hp-mini` is
reported by the healthchecks.io dead-man instead.
