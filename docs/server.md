# Dedicated server (profile `server-zfs`)

A dedicated server with two NVMe disks (Hetzner, OVH; BIOS or UEFI) runs NixOS as router and hypervisor: the router
configuration on the host, guests as libvirt VMs. Both disks hold a BIOS boot partition, an ESP and a ZFS partition;
`rpool` mirrors the ZFS partitions. GRUB is installed on both disks (BIOS and UEFI), so either disk boots the box.

## Site file

Only what differs from the other sites:

```yaml
hardware:
  profile: server-zfs
  disks: [/dev/disk/by-id/nvme-<disk 1>, /dev/disk/by-id/nvme-<disk 2>]
  kernelParams: ["console=tty0", "console=ttyS1,115200n8"]  # OVH serial console
system:
  watchdog: 0s          # the provider's reset API recovers a hung box
  autoReboot: {enabled: true}  # reboots in a window after a kernel, initrd or module change
hypervisor: {enabled: true}
network:
  trustedNetworks: {wan: false}  # v4/v6 as before; was true for the transfer net
  wan:                  # static, as the provider documents it
    mac: "<NIC MAC>"
    v4: {method: static, address: <ip>, netmask: <n>, gateway: <gw>, onLink: true, announce: false}  # onLink for a /32
  lan:
    mac: "<LAN MAC>"    # unchanged: it becomes the MAC of the bridge
    bridge: true        # guests attach to the bridge `lan0`
firewall:
  hairpin: true         # LAN hosts reach the forwards on the WAN address
  services: {ssh: {from: [lan, trusted, wan]}}  # CI and `./router` use the management address
```

Public SSH is break-glass: keys only, the site's deploy key, watched by CrowdSec (if enabled); `virt` is reachable
wherever SSH is. Set `deploy.automated: false` before the site file changes for a reinstall (CI would deploy it to the
old system).

## Install from the provider's rescue system

> [!WARNING]
> A reinstall destroys every guest: `rpool/guests` is on the wiped disks and this repository keeps no copy.
> Copy the guest disks elsewhere first, or make sure the guest repositories can rebuild them.

1. In the rescue system, clear the old metadata so that nothing is active afterwards:

   ```bash
   mdadm --stop --scan
   vgchange -an
   zpool labelclear -f <old ZFS partitions>
   wipefs -a <all partitions and both disks>
   lsblk   # nothing may be active
   ```

2. Put the site's deploy public key into root's `authorized_keys` in the rescue system:

   ```bash
   # on the workstation: append the public key to root's authorized_keys on the rescue system
   ssh-keygen -y -f ../infrastructure/outputs/keys/<site>/deploy-key | ssh root@<ip> 'cat >> ~/.ssh/authorized_keys'
   ```

3. On the workstation (in `nix/`), install:

   ```bash
   ./router install <site> <ip>
   ```

   It asks for the site name, then kexecs into an installer in RAM (the rescue system needs internet), installs and
   reboots (about 10 minutes). On a NixOS installer (an ISO) it skips the kexec.

4. If the installer's address differs after the kexec (a DHCP client id that the provider does not know), run the
   command again with the new address.

After a reinstall of a reflector (`bgp.evpn.reflector`), remove the router's old NetBird peer: two peers with its name stop `pulumi up`.

Then [validation.md](validation.md) sections 1-8.

## Disks

The host id of the pool derives from the host name: after a rename the root pool needs one `zpool import -f` from the
rescue system.

With one disk missing the box boots from the other, the pool is `DEGRADED` and `./router health` warns. A deploy then
fails in `grub-install` (it installs GRUB on both disks) and rolls back: replace the disk first.

## Guests

A guest repository keeps one spec per VM; `./router libvirt-deploy <site> <spec>` deploys it ([libvirt.md](libvirt.md)).
`./router virsh <site> <args>` runs `virsh` on the host as the user `virt` (the keys of `deploy`).

- Disks: zvols in the pool `guests` (`rpool/guests`, quota 360 GiB; the ARC caches metadata only), created sparse (the
  volblocksize is the OpenZFS default of 16K).
- Installer images: the directory pool `iso`.
- Network: a bridge interface on `lan0`; libvirt defines no networks.
- On shutdown the guests get an ACPI shutdown and 300 s.
