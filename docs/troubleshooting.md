# Troubleshooting

The healthy state is described in [validation.md](validation.md). This page lists failures by symptom. Router commands
run from `nix/`.

## Router unreachable over the mesh

A router boots and serves its LAN without the mesh, but `./router` and CI reach it on its mgmt address, which is its LAN
address: from another site that needs the mesh. `ROUTER_ADDRESS` makes `./router` use another address, with the pinned
host key. `./router` needs current site data: from the last `pulumi up`, or copied from the bucket:

```bash
# in infrastructure/: copy the site data and one site's keys (needs aws, yq and a Vault login for fnox)
umask 077
fnox exec -- sh -c 'AWS_ACCESS_KEY_ID=$SCW_ACCESS_KEY AWS_SECRET_ACCESS_KEY=$SCW_SECRET_KEY \
  aws s3 cp --recursive --region "$SCW_DEFAULT_REGION" --endpoint-url "https://s3.$SCW_DEFAULT_REGION.scw.cloud" \
  "s3://$(yq -r ".config.\"homelab-router-infrastructure:bucketId\"" Pulumi.prod.yaml)/router-infrastructure/prod/" \
  outputs/ --exclude "*" --include "sites/*" --include "keys/<site>/*"'
```

| Site                     | Way in without the mesh                                                            |
|--------------------------|------------------------------------------------------------------------------------|
| `ovh-bhs-router-001`     | public SSH on the WAN address                                                      |
| `hetzner-fra-router-001` | login only, through the Proxmox host (no `./router`: no jump host support)         |
| `vie-router-001`         | a machine on its LAN; the mgmt address works unchanged                             |

```bash
# OVH: check and deploy over the public address
ROUTER_ADDRESS=<wan ipv4 address> ./router health ovh-bhs-router-001
ROUTER_ADDRESS=<wan ipv4 address> ./router deploy ovh-bhs-router-001

# Hetzner: write the pinned host key, then log in through the Proxmox host
sed -n 's/.*hostKey = "\(.*\)";.*/10.10.0.1 \1/p' \
  ../infrastructure/outputs/sites/hetzner-fra-router-001/vars.nix > /tmp/hetzner_known_hosts
ssh -J root@<proxmox host> -i ../infrastructure/outputs/keys/hetzner-fra-router-001/deploy-key \
  -o UserKnownHostsFile=/tmp/hetzner_known_hosts -o StrictHostKeyChecking=yes deploy@10.10.0.1
```

`health` reports BGP as failed while the mesh is down.

## A change broke the router

To undo a change on the router without the workstation:

```bash
# list the generations
sudo nix-env --profile /nix/var/nix/profiles/system --list-generations
# make an older one current and activate it
sudo nix-env --profile /nix/var/nix/profiles/system --switch-generation <n>
sudo /nix/var/nix/profiles/system/bin/switch-to-configuration switch
```

Revert the commit too: the next CI deploy brings the change back.

No user has a password, so a console gives no login. If SSH is gone, pick an older generation in the boot menu (keyboard
and screen on a physical router, the provider's KVM or the hypervisor console otherwise), then run the last two commands
above over SSH: without them the next reboot boots the newest generation again.

## `./router health` fails DNS or DHCP

- DNS: `journalctl -u adguardhome -b`; then check that the router reaches the upstreams in `nix/modules/dns.nix`.
- DHCP: `ss -ulnp | grep -E ':(67|547)\b'`, then `journalctl -u kea-dhcp4-server -u kea-dhcp6-server -b`.

## DHCPv6 clients get no answer after a boot

Kea DHCPv6 can start without its socket on 547 and then runs without answering anyone.

- Check: `ss -ulnp | grep -E ':(67|547)\b'` and `journalctl -u kea-dhcp6-server -b`.
- Fix: restart `kea-dhcp6-server`. `service-sockets-max-retries` in `nix/modules/dhcp.nix` prevents the failure on
  later boots.

## BGP session is not `Established`

`./router health <site>` shows the sessions; for the details: `./router ssh <site> "sudo vtysh -c 'show bgp summary'"`.

- `Active` or `Connect`: no TCP session. The peer is unreachable or not listening: test the address (`ping -6`) and
  TCP 179.
- `Idle`: the peer reset the session. See the reset reason in `show bgp neighbors <peer>`.

## `./router health` warns that a reflector, upstream or LAN neighbor is missing

`show bgp summary` names the session.

- A reflector: check that its router is deployed and connected in NetBird.
- A LAN neighbor (e.g. a cluster): check that it is running and reachable on the LAN.
- An upstream: ping its neighbor address. No answer means the tunnel is down: check `remoteIp` and `key`. After a change, see [Changing or Removing an Upstream Tunnel](#changing-or-removing-an-upstream-tunnel).

## Changing or Removing an Upstream Tunnel

Deploy the change first. No reboot is needed. `<iface>` is the upstream's `interfaceName` and `<site>` the site's name.

```bash
# from nix/: open a shell on the router
./router ssh <site>
# on the router: show the running tunnel (remote, key, MTU) and its addresses
ip -d link show <iface>
ip addr show <iface>
```

If a **changed** tunnel still shows old values, create it again on the router:

```bash
# the WAN device of the site, taken from its default route
wan=$(ip -4 route show default | sed -n '1s/.* dev \([^ ]*\).*/\1/p')
# delete the tunnel, then let networkd create it again from the deployed configuration
sudo ip link del <iface> && sudo networkctl reload && sudo networkctl reconfigure "$wan"
```

**Attention**: reconfiguring the WAN device can interrupt the connection for a moment. Run the last line as one command, so that it completes if the SSH session drops.

A **removed** tunnel stays on the router, blocked by the firewall. Delete it:

```bash
sudo ip link del <iface>
```

Then check the site's sessions from `nix/`:

```bash
./router health <site>
```

## Two clients get the same DHCPv6 DUID

A cloned VM keeps its machine-id. Reset it (`sudo rm /etc/machine-id && sudo systemd-machine-id-setup`) and reboot, or
create a fresh VM.
