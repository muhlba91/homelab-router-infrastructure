# Router validation

Run after a first install, a migration or a risky change, from `nix/` (site data as for `./router deploy`). Each check
shows what a healthy router returns. Placeholders: `<site>`, `<LAN_V4>` (the site's LAN address), `<REMOTE>` (a LAN
address of another site), `<PUBLIC_IP>`, `<management address>` (the site's `mgmt.address`).

## 1. Health

```bash
./router health <site>
```

`ok bgp: n/n established` (`warn bgp:` means that a reflector, upstream or LAN neighbor is missing), `ok dns`, `ok dhcpv4`,
`ok dhcpv6`, `ok failed units: 0`, no pending-reboot warning.

## 2. NetBird (sites with NetBird)

```bash
./router ssh <site> sudo netbird-backbone status -d
```

The hub and every other site `Connected`, `Connection type: P2P`. `Relayed` works but is slower: UDP 51820 does not
reach the router (firewall or NAT in front of it).

## 3. EVPN (sites with EVPN)

```bash
./router ssh <site> "sudo vtysh -c 'show bgp l2vpn evpn summary'"
./router ssh <site> "sudo vtysh -c 'show bgp l2vpn evpn route type prefix self-originate'"
./router ssh <site> "ip -4 route show proto bgp | grep -vc 'src <LAN_V4>'; ip -6 route show proto bgp | wc -l; ip nexthop"
```

- `hub-evpn` and the `<site>-evpn` of every reflector established, prefixes received (the other sites).
- Self-originated: only the site's own prefixes (LAN, announced WAN nets, public prefixes, loopbacks), the ones its transit neighbors announce, and `::/0` while an own upstream is up.
- `0` IPv4 routes without the LAN address as source, more than `0` IPv6 routes, no nexthop objects.

### Egress (sites with `evpn.egress`)

```bash
./router ssh <site> "ip -6 rule | grep -A1 'suppress_prefixlength 0'; ip -6 route show table 1001 default"
./router ssh <site> "ping -c2 -I <SOURCE> 2001:4860:4860::8888"
```

- Two rules per source: the main table without default routes, then the mesh table.
- The mesh table's default route points to the hub (or to an own upstream); the site's own default route is unchanged.
- `<SOURCE>` (an address inside the egress sources) reaches the internet.

### Upstreams (sites with `bgp.upstreams`)

```bash
./router ssh <site> "sudo vtysh -c 'show bgp ipv6 unicast summary'"
./router ssh <site> "ip -6 route show default; ip -6 route show table 1001 default"
```

- Every upstream is established.
- The first command shows the default route of the provider, the second one a route through a `gre-` interface.

## 4. Traffic from the router

```bash
./router ssh <site> "ping -c2 <REMOTE>; ping -c2 1.1.1.1"
./router ssh <site> "ping -c2 -I <LAN_V6> <REMOTE_V6>"
./router ssh <site> "dig +short @127.0.0.1 nixos.org; dig +short @127.0.0.1 <host>.<other site's domain>"
```

The pings answer (IPv6 to another site needs the router's LAN address as source); both names resolve (the second through a conditional forward). The AdGuard UI needs a login:
`curl -s -o /dev/null -w '%{http_code}' http://<LAN_V4>:3000/control/status` answers `401`.

## 5. From outside the site

- From another site: `ping <LAN_V4>`; LAN hosts answer as well.
- An announced WAN net (`network.wan.v4.announce`): its gateway answers from another site, e.g. `ssh root@<gateway>`.
- From the internet: only what the site opens answers (`nc -vz <PUBLIC_IP> <port>`: forwards, `extraForwardRules`, services open to `wan`), everything else times out.

## 6. LAN clients (sites with clients)

On a client: a DHCPv4 and DHCPv6 lease, `ping 1.1.1.1` (NAT), `ping <REMOTE>` (routed, no NAT), `dig <name>` (the
router's DNS).

## 7. Reboot

A full stop and start of the VM (it also applies changed VM hardware), a power cycle of a physical box, or
`./router ssh <site> sudo systemctl reboot`, then sections 1-3 again: the router is back within a minute.

Keep the rollback of a migration (VM snapshot or the old box) until the router has run for a while without
findings.

## 8. Server (profile `server-zfs`)

```bash
./router ssh <site> "sudo zpool status -x; findmnt /boot; findmnt /boot-fallback; sudo ls /boot/EFI/BOOT /boot-fallback/EFI/BOOT"
./router ssh <site> "sudo virsh -c qemu:///system net-list --all; sudo virsh -c qemu:///system pool-list; sudo nft list tables | grep -c libvirt"
./router virsh <site> list
```

- `all pools are healthy`; both ESPs are mounted and hold `EFI/BOOT/BOOTX64.EFI`.
- No libvirt networks, the pools `guests` and `iso` are active, `nft` lists no libvirt tables (`0`).
- `virsh` over SSH from the workstation answers.
- Boot from each disk alone (IPMI or the KVM console: boot order, or a disk removed): the box boots, the pool is
  `DEGRADED` and `./router health` warns.
