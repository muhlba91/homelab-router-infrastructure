# EVPN/L3VNI over the NetBird underlay: the hub (and sites with evpn.reflector) reflects
# the routes of all sites (type-5); traffic goes site-to-site directly over the overlay.
# VRF `mesh` carries only the L3VNI; the LAN and all services stay in the default VRF and
# FRR leaks routes both ways (modules/bgp.nix). Devices: VRF <- bridge (router MAC) <- VXLAN.
# The VXLAN's local address is our NetBird overlay IP, which only exists after the first
# enrollment: networkd builds VRF + bridge, a small unit creates/updates the VXLAN device
# from wt0's address and keeps its settings (timer: also heals a re-enrollment).
# Egress: sources of the public prefixes use the default route of the mesh table (policy rules:
# an own upstream, else the hub), after the specific routes of the main table.
# Traffic from the mesh to the networks the site announces is routed by the main table, never by
# the hub's default route in the mesh table (a loop).
{
  config,
  lib,
  pkgs,
  rlib,
  ...
}:
let
  cfg = config.router;
  ev = cfg.evpn;
  inherit (cfg.derived)
    evpnBridge
    evpnVxlan
    evpnRmac
    vxlanOverhead
    vxlanPort
    netbirdUnit
    ;
  wt = cfg.transport.netbird.iface;
  # Whether an egress source lies inside a prefix of the site.
  ownSource = s: lib.any (p: rlib.within6 p.prefix s) cfg.publicV6;
  # The IPv6 networks the site announces.
  siteNetworks =
    map (p: p.prefix) cfg.publicV6
    ++ cfg.bgp.originate6
    ++ lib.optional (cfg.derived.wanNet6 != null) cfg.derived.wanNet6;
  # Policy rule priorities: traffic to the site's networks, then the egress: the main
  # table first (below the default rule of the main table, 32766), then the mesh table.
  sitePrio = 499;
  mainPrio = 500;
  meshPrio = 501;

  vtepScript = pkgs.writeShellApplication {
    name = "evpn-vtep";
    runtimeInputs = [
      pkgs.iproute2
      pkgs.jq
    ];
    text = ''
      vtep=$(ip -j -4 addr show dev ${wt} 2>/dev/null | jq -r '.[0].addr_info[0].local // empty' || true)
      # Not ready yet (e.g. NetBird restarting): the timer retries.
      [ -n "$vtep" ] || { echo "${wt} has no IPv4 address yet"; exit 0; }
      ip link show ${evpnBridge} >/dev/null 2>&1 || { echo "${evpnBridge} missing"; exit 1; }
      if ip link show ${evpnVxlan} >/dev/null 2>&1; then
        case "$(ip -d -o link show ${evpnVxlan})" in
          *" local $vtep "*) ;;
          *)
            echo "VTEP changed: re-creating ${evpnVxlan} with local $vtep"
            ip link del ${evpnVxlan}
            ;;
        esac
      fi
      if ! ip link show ${evpnVxlan} >/dev/null 2>&1; then
        ip link add ${evpnVxlan} type vxlan id ${toString ev.vni} local "$vtep" dstport ${toString vxlanPort} nolearning
        ip link set ${evpnVxlan} addrgenmode none
        echo "${evpnVxlan}: local $vtep"
      fi
      # Every run: a changed configuration also reaches an existing device.
      ip link set ${evpnVxlan} master ${evpnBridge} mtu ${toString ev.mtu}
      ip link set ${evpnVxlan} type bridge_slave neigh_suppress on learning off
      ip link set ${evpnVxlan} up
    '';
  };
in
{
  config = lib.mkIf ev.enable {
    assertions = [
      {
        assertion = cfg.transport.netbird.enable;
        message = "router.evpn needs router.transport.netbird (the VXLAN runs over the overlay)";
      }
      {
        assertion = ev.mtu <= cfg.transport.netbird.mtu - vxlanOverhead;
        message = "router.evpn.mtu must be at most router.transport.netbird.mtu - ${toString vxlanOverhead} (VXLAN overhead)";
      }
      {
        assertion = cfg.bgp.enable;
        message = "router.evpn needs router.bgp.enable (the routes are exchanged with the hub over BGP)";
      }
      {
        assertion = !ev.egress.enable || ev.egress.sources != [ ];
        message = "router.evpn.egress needs sources (router.publicV6 is empty)";
      }
      {
        assertion = !ev.egress.enable || lib.all ownSource ev.egress.sources;
        message = "router.evpn.egress.sources must lie inside router.publicV6 (other sources are not ours)";
      }
      {
        assertion = !ev.egress.enable || !lib.elem "::/0" cfg.bgp.accept6;
        message = "router.bgp.accept6 must not contain ::/0 with router.evpn.egress (the hub's default route would replace the site's)";
      }
    ];

    boot.kernelModules = [
      "vrf"
      "vxlan"
    ];
    boot.kernel.sysctl = {
      # Traffic from other sites reaches the router's own addresses through the VRF
      # device; sockets of the default VRF (sshd, AdGuard, ...) accept it only with these.
      "net.ipv4.tcp_l3mdev_accept" = 1;
      "net.ipv4.udp_l3mdev_accept" = 1;
    };

    systemd.network.netdevs."40-${ev.vrf}" = {
      netdevConfig = {
        Kind = "vrf";
        Name = ev.vrf;
      };
      vrfConfig.Table = ev.table;
    };
    systemd.network.networks."40-${ev.vrf}" = {
      matchConfig.Name = ev.vrf;
      linkConfig.RequiredForOnline = "no";
      # Egress: the specific routes of the main table first (the LAN, the other sites), then
      # the default route of the mesh table (an own upstream, else the hub); without one, the site's default route.
      routingPolicyRules =
        map (n: {
          Family = "ipv6";
          To = n;
          Table = "main";
          Priority = sitePrio;
        }) siteNetworks
        ++ lib.optionals ev.egress.enable (
          lib.concatMap (source: [
            {
              Family = "ipv6";
              From = source;
              Table = "main";
              SuppressPrefixLength = 0;
              Priority = mainPrio;
            }
            {
              Family = "ipv6";
              From = source;
              Table = ev.table;
              Priority = meshPrio;
            }
          ]) ev.egress.sources
        );
    };
    systemd.network.netdevs."41-${evpnBridge}" = {
      netdevConfig = {
        Kind = "bridge";
        Name = evpnBridge;
        MACAddress = evpnRmac;
        MTUBytes = toString ev.mtu;
      };
      bridgeConfig = {
        STP = false;
        ForwardDelaySec = 0;
      };
    };
    systemd.network.networks."41-${evpnBridge}" = {
      matchConfig.Name = evpnBridge;
      networkConfig = {
        VRF = ev.vrf;
        LinkLocalAddressing = "no";
        ConfigureWithoutCarrier = true;
      };
      linkConfig.RequiredForOnline = "no";
    };

    router.mesh.interfaces = [
      evpnBridge
      ev.vrf
    ];

    systemd.services.evpn-vtep = {
      description = "VXLAN ${evpnVxlan} with the NetBird overlay IP as local VTEP";
      after = [
        "systemd-networkd.service"
        "${netbirdUnit}.service"
      ];
      wants = [ "${netbirdUnit}.service" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe vtepScript;
      };
    };
    systemd.timers.evpn-vtep = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "15s"; # the first enrollment may take a moment
        OnUnitActiveSec = "1min";
      };
    };
  };
}
