# `router-health` (./router health, after every deploy): BGP, DNS, DHCP sockets, failed units. One EVPN
# session is enough; a missing reflector, upstream or LAN neighbor only warns, as do a pending reboot and
# a full or degraded server-zfs pool (unreadable: failure). Exits 1 on a failure.
{
  config,
  lib,
  pkgs,
  rlib,
  ...
}:
let
  bgp = config.services.frr.bgpd.enable;
  ev = config.router.evpn;
  # Neighbors whose absence does not fail the check: own upstreams and LAN neighbors (e.g. a
  # cluster that is down for maintenance must not stop the deploy of the next router).
  optional =
    lib.concatMap (u: u.addresses) config.router.bgp.upstreams
    ++ map (p: p.address) (
      lib.filter (p: p.iface == config.router.derived.lanIf) config.router.bgp.peers
    );
  redundantEvpn = ev.enable && (ev.reflector || ev.reflectors != [ ]);
  # Appended to `rc=0`, so that the script of sites without the pool is unchanged.
  poolCheck = lib.optionalString (config.router.hardware.profile == "server-zfs") (
    let
      pool = "rpool";
    in
    ''

      cap=$(zpool list -H -o capacity ${pool} 2>/dev/null | tr -d %) || cap=""
      if [ -z "$cap" ]; then echo "FAIL zfs pool ${pool}: not readable"; rc=1
      elif [ "$cap" -gt 75 ]; then echo "warn zfs pool ${pool} is $cap% full"
      else echo "ok   zfs pool ${pool}: $cap% used"; fi
      state=$(zpool list -H -o health ${pool} 2>/dev/null) || state=UNAVAILABLE
      [ "$state" = ONLINE ] || echo "warn zfs pool ${pool} is $state"''
  );
in
{
  environment.systemPackages = [
    (pkgs.writeShellApplication {
      name = "router-health";
      runtimeInputs = [
        pkgs.dnsutils
        pkgs.iproute2
        pkgs.jq
      ]
      ++ lib.optional (poolCheck != "") config.boot.zfs.package;
      text = ''
        rc=0${poolCheck}
        ${lib.optionalString bgp ''
          up=""; total=""
          for _ in $(seq 12); do
            # No answer (FRR restarting) = not ready yet.
            read -r up total < <(vtysh -c "show bgp summary json" 2>/dev/null |
              jq -r '[.[] | .peers? // {} | .[].state] | "\(map(select(. == "Established")) | length) \(length)"') || true
            [ -n "$total" ] && [ "$up" = "$total" ] && break
            sleep 5
          done
          if [ -n "$total" ] && [ "$up" = "$total" ]; then echo "ok   bgp: $up/$total established"
          ${lib.optionalString (redundantEvpn || optional != [ ]) ''
            elif [ -n "$total" ] && vtysh -c "show bgp summary json" 2>/dev/null | jq -e --argjson o ${lib.escapeShellArg (builtins.toJSON optional)} '
              def up: .value.state == "Established";
              ([del(.l2VpnEvpn)[] | .peers? // {} | to_entries[] | select(IN(.key; $o[]) | not)] | all(up))${lib.optionalString ev.enable ''

                and ([.l2VpnEvpn.peers // {} | to_entries[]] | any(up))''}' >/dev/null; then
              echo "warn bgp: $up/$total established (a reflector, upstream or LAN neighbor is missing)"''}
          else echo "FAIL bgp: ''${up:-?}/''${total:-?} established"; rc=1; fi
        ''}
        # AdGuard and Kea may still be starting after the deploy. A random name: a cached answer
        # would hide broken upstreams.
        dns="" dhcp4="" dhcp6=""
        for _ in $(seq 12); do
          dns=$(dig @127.0.0.1 +time=2 +tries=1 "health-$SRANDOM.quad9.net" A 2>/dev/null |
            grep -E 'status: (NOERROR|NXDOMAIN)') || true
          dhcp4=$(ss -Huln 'sport = :67') || true
          dhcp6=$(ss -Huln 'sport = :547') || true
          [ -n "$dns" ] && [ -n "$dhcp4" ] && [ -n "$dhcp6" ] && break
          sleep 5
        done
        if [ -n "$dns" ]; then echo "ok   dns"; else echo "FAIL dns: no answer through AdGuard on 127.0.0.1 (AdGuard or its upstreams)"; rc=1; fi
        if [ -n "$dhcp4" ]; then echo "ok   dhcpv4"; else echo "FAIL dhcpv4: nothing listens on udp 67"; rc=1; fi
        if [ -n "$dhcp6" ]; then echo "ok   dhcpv6"; else echo "FAIL dhcpv6: nothing listens on udp 547"; rc=1; fi
        failed=$(systemctl --failed --no-legend --plain)
        if [ -z "$failed" ]; then echo "ok   failed units: 0"; else echo "$failed"; echo "FAIL failed units"; rc=1; fi
        for p in ${toString rlib.bootFiles}; do
          if [ "$(readlink /run/booted-system/$p)" != "$(readlink /run/current-system/$p)" ]; then
            echo "warn reboot required: the booted $p is not the current one"
            break
          fi
        done
        exit "$rc"
      '';
    })
  ];
}
