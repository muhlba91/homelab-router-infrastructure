# Firewall (nftables). Zones: lan, wan, mesh (the EVPN devices: other sites, but also the
# internet, which reaches the public prefixes through the hub or another site's upstream)
# and trusted (sources in trusted.v4/v6; on the WAN only with trusted.onWan). Contents:
# services on the router (defaults below), rules generated from the features, port
# forwards, the announced WAN nets, reply-to on the WAN, NAT44/NAT66 and the drop log.
{
  config,
  lib,
  rlib,
  ...
}:
let
  cfg = config.router;
  d = cfg.derived;
  nb = cfg.transport.netbird;
  ev = cfg.evpn;
  inherit (rlib) nftSet quote isV6;
  inherit (d) vxlanPort;
  # Trusted sources count on the WAN only where it is a private network of ours.
  notWan = lib.optionalString (!cfg.trusted.onWan) ''iifname != "${wanIf}" '';

  inherit (d) wanIf lanIf anyBfd;
  # Own upstreams (upstreams.nix): the tunnel interfaces and the networks behind them.
  hasUpstreams = d.upstreamIfs != [ ];
  upstreamSet = nftSet (quote d.upstreamIfs);
  publicSet = nftSet cfg.bgp.upstreamNetworks;
  upstreamPeers = nftSet (lib.concatMap (u: u.addresses) cfg.bgp.upstreams);
  # The largest TCP segment on the way from an upstream to any site.
  upstreamMss =
    lib.foldl' lib.min ev.mtu (map (u: u.gre.mtu) (lib.filter (u: u.gre != null) cfg.bgp.upstreams))
    - 60;
  # A tunnel removed from the configuration stays until the next reboot (networkd deletes none).
  staleTunnels = ''iifname "gre-*" ${lib.optionalString hasUpstreams "iifname != ${upstreamSet} "}drop'';
  echoIfs = if hasUpstreams then nftSet (quote ([ wanIf ] ++ d.upstreamIfs)) else ''"${wanIf}"'';
  greRemotes = nftSet (map (u: u.gre.remote) (lib.filter (u: u.gre != null) cfg.bgp.upstreams));
  upstreamBgp = lib.concatMapStringsSep "\n        " (
    u: ''iifname "${u.iface}" ip6 saddr ${nftSet u.addresses} tcp dport 179 accept''
  ) cfg.bgp.upstreams;
  wanNet = d.wanNet4;
  inherit (d) wanNet6;
  meshIfs = cfg.mesh.interfaces; # set by modules/evpn.nix
  hasMesh = meshIfs != [ ];
  meshSet = nftSet (quote meshIfs);

  # BGP neighbors by address family of the neighbor *address* (none while BGP is off).
  # Neighbors bound to an interface (`iface`) are accepted from that interface only (a
  # directly connected peer must not be reachable from elsewhere with a forged source);
  # the others (overlay hub, multihop) come in by address alone.
  peers = lib.optionals cfg.bgp.enable cfg.bgp.peers;
  peersOf = v6: lib.filter (p: isV6 p.address == v6) peers;
  bgpPeers4 = map (p: p.address) (lib.filter (p: p.iface == null) (peersOf false));
  bgpPeers6 = map (p: p.address) (lib.filter (p: p.iface == null) (peersOf true));
  # Accept rules for `match` (e.g. `tcp dport 179`) from the peers of one family.
  peerRules =
    v6: match: suffix:
    let
      fam = if v6 then "ip6" else "ip";
      set = if v6 then "bgp_peers6" else "bgp_peers4";
      byAddress = if v6 then bgpPeers6 else bgpPeers4;
      bound = lib.filter (p: p.iface != null) (peersOf v6);
    in
    lib.concatStringsSep "\n        " (
      lib.optional (byAddress != [ ]) "${fam} saddr @${set} ${match} accept${suffix}"
      ++ map (p: ''iifname "${p.iface}" ${fam} saddr ${p.address} ${match} accept${suffix}'') bound
    );
  replyMark = d.wanReply.markHex;
  # Last rule before the drop policy: what is left from the WAN is dropped, rate-limited log.
  ld = cfg.firewall.logDrops;
  logDrop =
    chain:
    lib.optionalString ld.enable ''iifname "${wanIf}" limit rate ${ld.rate} burst ${toString ld.burst} packets log prefix "nft-drop-${chain}: " level info'';

  # Services: one commented rule group per name, one rule per zone (trusted: v4 + v6).
  zoneMatch = {
    lan = [ ''iifname "${lanIf}"'' ];
    mesh = lib.optional hasMesh "iifname ${meshSet}";
    trusted = [
      "${notWan}ip saddr @trusted4"
      "${notWan}ip6 saddr @trusted6"
    ];
    wan = [ ''iifname "${wanIf}"'' ];
  };
  portSet = s: nftSet (map toString s.ports);
  l4 =
    s:
    if s.proto == "both" then
      "meta l4proto { tcp, udp } th dport ${portSet s}"
    else
      "${s.proto} dport ${portSet s}";
  serviceRules = lib.concatStringsSep "\n  " (
    lib.mapAttrsToList (
      name: s:
      lib.concatStringsSep "\n  " (
        [ "# ${name}: ${s.proto} ${portSet s} from ${lib.concatStringsSep ", " s.from}" ]
        ++ map (m: "${m} ${l4 s} accept") (lib.concatMap (z: zoneMatch.${z}) s.from)
      )
    ) (lib.filterAttrs (_: s: s.enable) cfg.firewall.services)
  );
  siteRules =
    opt:
    lib.optionalString (cfg.firewall.${opt} != "") ''
      # Site rules (router.firewall.${opt})
      ${cfg.firewall.${opt}}
    '';
  service =
    proto: ports: from:
    lib.mapAttrs (_: lib.mkDefault) { inherit proto ports from; };
  # DNAT rules of router.firewall.forwards.v4/v6 (same shape; `saddr` = ip or ip6): from the
  # WAN, and with firewall.hairpin from the LAN to the WAN address `wanAddr`.
  dnatRule =
    {
      saddr,
      iif,
      daddr ? null,
    }:
    f:
    ''iifname "${iif}" ${lib.optionalString (daddr != null) "${saddr} daddr ${daddr} "}${
      lib.optionalString (f.from != null) "${saddr} saddr ${nftSet f.from} "
    }${f.proto} dport ${nftSet (map toString f.ports)} dnat to ${f.to}'';
  dnatRules =
    saddr: wanAddr: forwards:
    lib.concatStringsSep "\n        " (
      map (dnatRule {
        inherit saddr;
        iif = wanIf;
      }) forwards
      ++ lib.optionals (cfg.firewall.hairpin && wanAddr != null) (
        map (dnatRule {
          inherit saddr;
          iif = lanIf;
          daddr = wanAddr;
        }) forwards
      )
    );
  # A hairpinned connection is masqueraded towards the LAN, so the target answers through the
  # router. Appended to the last rule of the chain: no new line for sites without hairpin.
  hairpinMasq =
    saddr: net: forwards:
    lib.optionalString (
      cfg.firewall.hairpin && forwards != [ ]
    ) "\n        oifname \"${lanIf}\" ${saddr} saddr ${net} ct status dnat masquerade";
in
{
  assertions = [
    {
      assertion = cfg.firewall.forwards.v6 == [ ] || cfg.nat66.enable;
      message = "router.firewall.forwards.v6 needs router.nat66.enable (a routable LAN needs no DNAT: firewall.extraForwardRules)";
    }
    {
      assertion = !cfg.firewall.hairpin || cfg.firewall.forwards.v4 == [ ] || d.wanAddr4 != null;
      message = "router.firewall.hairpin needs a static router.wan.v4.address for router.firewall.forwards.v4";
    }
    {
      assertion = !cfg.firewall.hairpin || cfg.firewall.forwards.v6 == [ ] || d.wanAddr6 != null;
      message = "router.firewall.hairpin needs a static router.wan.v6.address for router.firewall.forwards.v6";
    }
    {
      assertion = !cfg.wan.v4.announce || (cfg.wan.v4.method == "static" && cfg.wan.v4.address != null);
      message = "router.wan.v4.announce needs a static WAN IPv4 address";
    }
    {
      assertion =
        !cfg.wan.v6.announce
        || (
          cfg.wan.v6.method == "static"
          && cfg.wan.v6.address != null
          && builtins.match "f[cd].*" (lib.toLower cfg.wan.v6.address) != null
        );
      message = "router.wan.v6.announce needs a static WAN IPv6 ULA address (fc00::/7)";
    }
  ];

  # Default services (ports from the service modules); a site overrides single fields or
  # disables one in its vars.
  router.firewall.services = {
    dhcp = service "udp" [ 67 547 ] [ "lan" ]; # Kea (v4 + v6)
    dns = service "both" [ config.services.adguardhome.settings.dns.port ] [ "lan" "trusted" ]; # not mesh: an open resolver
    dns-ui =
      service "tcp"
        [
          (lib.toInt (lib.last (lib.splitString ":" config.services.adguardhome.settings.http.address)))
        ]
        [ "lan" "trusted" ]; # AdGuard web UI/API
    ntp = service "udp" [ 123 ] [ "lan" ]; # chrony
    ssh = service "tcp" config.services.openssh.ports [
      "lan"
      "trusted"
    ];
  };

  networking.nftables.enable = true;
  # A reload must leave foreign tables alone (NetBird's own tables, see
  # transport.netbird.enforcePolicies). Ours are all `networking.nftables.tables`: each
  # deletes and recreates itself.
  networking.nftables.flushRuleset = false;

  # Port forwards live in the nat table; `ct status dnat` lets them through.
  networking.nftables.tables.router = {
    family = "inet";
    content = ''
      set trusted4 { type ipv4_addr; flags interval; elements = ${nftSet cfg.trusted.v4} }
      set trusted6 { type ipv6_addr; flags interval; elements = ${nftSet cfg.trusted.v6} }
      ${lib.optionalString (
        bgpPeers4 != [ ]
      ) "set bgp_peers4 { type ipv4_addr; elements = ${nftSet bgpPeers4} }"}
      ${lib.optionalString (
        bgpPeers6 != [ ]
      ) "set bgp_peers6 { type ipv6_addr; elements = ${nftSet bgpPeers6} }"}

      chain input {
        type filter hook input priority filter; policy drop;
        ${staleTunnels}
        ${lib.optionalString hasUpstreams ''
          # Upstreams: no IPv4, and no forged senders (a neighbor's own address may be a ULA)
          iifname ${upstreamSet} meta nfproto ipv4 drop
          iifname ${upstreamSet} ip6 saddr @trusted6 ip6 saddr != ${upstreamPeers} drop
        ''}
        ct state vmap { established : accept, related : accept, invalid : drop }
        iifname "lo" accept
        # Echo from the internet is limited per source; every other ICMP type stays open
        # (neighbor discovery, router advertisements, path MTU discovery).
        iifname "${wanIf}" icmp type echo-request meter icmp_echo4 { ip saddr limit rate over ${cfg.firewall.icmpEchoRate} } drop
        iifname ${echoIfs} icmpv6 type echo-request meter icmp_echo6 { ip6 saddr limit rate over ${cfg.firewall.icmpEchoRate} } drop
        ip protocol icmp accept
        ip6 nexthdr icmpv6 accept
        ${lib.optionalString hasUpstreams ''
          # Upstreams: the tunnels, and on them only BGP and ICMPv6 (before the services: a source of
          # trusted.v6 is forged there)
          iifname "${wanIf}" ip saddr ${greRemotes} meta l4proto gre accept
          ${upstreamBgp}
          iifname ${upstreamSet} drop
        ''}

        # Services (router.firewall.services)
        ${serviceRules}

        # Infrastructure (generated from the features)
        ${lib.optionalString (cfg.wan.v6.method == "dhcp6") ''
          # DHCPv6 client: the server answers our multicast request from its link-local or from
          # the unspecified address, so conntrack does not match the reply
          iifname "${wanIf}" udp sport 547 udp dport 546 accept
        ''}
        ${lib.optionalString nb.enable ''
          # NetBird underlay: WireGuard from anywhere but the mesh (no tunnel through itself)
          ${lib.optionalString hasMesh "iifname != ${meshSet} "}udp dport ${toString nb.port} accept
        ''}
        # BGP only from the configured neighbours
        ${peerRules false "tcp dport 179" ""}
        ${peerRules true "tcp dport 179" ""}
        ${lib.optionalString anyBfd (peerRules false "udp dport { 3784, 4784 }" " # BFD")}
        ${lib.optionalString anyBfd (peerRules true "udp dport { 3784, 4784 }" " # BFD")}
        ${lib.optionalString ev.enable ''
          # EVPN: VXLAN only through the overlay, from its range (with enforcePolicies NetBird's
          # policies decide first). BGP to the hub is our outgoing session (the hub and the reflectors listen).
          iifname "${nb.iface}" ip saddr ${ev.underlay4} udp dport ${toString vxlanPort} accept
          ${lib.optionalString ev.reflector ''iifname "${nb.iface}" ip saddr ${ev.underlay4} tcp dport 179 accept # reflector: BGP of the sites''}
        ''}
        ${siteRules "extraInputRules"}
        ${logDrop "in"}
      }

      # Reply-to (routes: networking.nix): connections arriving on the WAN get a ct mark bit,
      # their packets from elsewhere (LAN replies, our own) the packet mark -> WAN table.
      chain wan_reply_pre {
        type filter hook prerouting priority mangle; policy accept;
        iifname "${wanIf}" ct state new ct mark set ct mark or ${replyMark}
        iifname != "${wanIf}" ct mark and ${replyMark} == ${replyMark} meta mark set meta mark or ${replyMark}
      }
      chain wan_reply_out {
        type route hook output priority mangle; policy accept;
        ct mark and ${replyMark} == ${replyMark} meta mark set meta mark or ${replyMark}
      }

      ${lib.optionalString (nb.enable && hasMesh) ''
        # NetBird underlay never into the mesh: a path check to an address the mesh routes (a
        # peer's LAN or client-NAT address) succeeds over the overlay, and the overlay would
        # then carry itself (a loop). The input chain refuses the other direction.
        chain output {
          type filter hook output priority filter; policy accept;
          oifname ${meshSet} udp sport ${toString nb.port} drop
        }
      ''}

      chain forward {
        type filter hook forward priority filter; policy drop;
        # Hairpin: a host on the LAN reaching a network routed via another LAN host (e.g. a
        # cluster's addresses). That host answers the client directly (same L2), so the router
        # sees one direction only and conntrack would drop the client's ACKs as invalid.
        iifname "${lanIf}" oifname "${lanIf}" accept
        ${staleTunnels}
        ${lib.optionalString hasUpstreams ''
          # Upstreams: only the public networks, and no forged senders (a neighbor's own address may
          # be a ULA: only its ICMPv6 passes, e.g. for the path MTU)
          iifname ${upstreamSet} meta nfproto ipv4 drop
          iifname ${upstreamSet} ip6 saddr @trusted6 ip6 saddr != ${upstreamPeers} drop
          iifname ${upstreamSet} ip6 saddr ${upstreamPeers} meta l4proto != ipv6-icmp drop
          iifname ${upstreamSet} ip6 daddr != ${publicSet} drop
          oifname ${upstreamSet} meta nfproto ipv4 drop
          oifname ${upstreamSet} ip6 saddr != ${publicSet} drop
          # Lowers the segment size of new connections to what fits into the tunnels and the mesh
          oifname ${upstreamSet} tcp flags syn tcp option maxseg size > ${toString upstreamMss} tcp option maxseg size set ${toString upstreamMss}
          iifname ${upstreamSet} tcp flags syn tcp option maxseg size > ${toString upstreamMss} tcp option maxseg size set ${toString upstreamMss}
          # Traffic of other sites passes before the connection state is checked (its other direction
          # may take another way); the site it belongs to filters it.
          iifname ${upstreamSet} oifname ${meshSet} accept
          iifname ${meshSet} oifname ${upstreamSet} accept
        ''}
        ${lib.optionalString hasMesh ''
          # TCP MSS follows the path MTU of the mesh (VXLAN 1370 < 1500), both directions (before
          # the rules that accept)
          oifname ${meshSet} tcp flags syn tcp option maxseg size set rt mtu
        ''}
        ct state vmap { established : accept, related : accept, invalid : drop }
        ip protocol icmp accept
        ip6 nexthdr icmpv6 accept

        iifname "${lanIf}" accept                       # lan -> anywhere
        ${lib.optionalString hasMesh ''
          # mesh -> lan (spoke: no transit): only our networks. The internet reaches the public
          # prefixes through the mesh too: its ports are opened per address (extraForwardRules)
          iifname ${meshSet} oifname "${lanIf}" ip saddr @trusted4 accept
          iifname ${meshSet} oifname "${lanIf}" ip6 saddr @trusted6 accept
        ''}
        ${lib.optionalString (hasMesh && wanNet != null) ''
          iifname ${meshSet} oifname "${wanIf}" ip daddr ${wanNet} accept  # mesh -> announced WAN net
        ''}
        ${lib.optionalString (hasMesh && wanNet6 != null) ''
          iifname ${meshSet} oifname "${wanIf}" ip6 daddr ${wanNet6} accept  # mesh -> announced WAN net
        ''}
        ct status dnat accept                           # port forwards
        ${lib.optionalString cfg.trusted.onWan ''
          iifname "${wanIf}" oifname "${lanIf}" ip saddr @trusted4 accept
          iifname "${wanIf}" oifname "${lanIf}" ip6 saddr @trusted6 accept
        ''}
        ${siteRules "extraForwardRules"}
        ${logDrop "fwd"}
      }
    '';
  };

  networking.nftables.tables.nat4 = {
    family = "ip";
    content = ''
      chain prerouting {
        type nat hook prerouting priority dstnat; policy accept;
        ${dnatRules "ip" d.wanAddr4 cfg.firewall.forwards.v4}
      }
      chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        ${lib.optionalString (wanNet != null) ''
          # The announced WAN net sees every site as the WAN address
          oifname "${wanIf}" ip daddr ${wanNet} masquerade
        ''}
        # Internet-bound only; our other networks (trusted.v4) are routed, not NATed.
        oifname "${wanIf}" ip saddr ${cfg.lan.v4Net} ip daddr != ${nftSet cfg.trusted.v4} masquerade${
          hairpinMasq "ip" cfg.lan.v4Net cfg.firewall.forwards.v4
        }
      }
    '';
  };

  # NAT66: a ULA LAN reaches the IPv6 internet through the WAN address; trusted.v6 is
  # routed, never NATed. Port forwards and the announced WAN net work as for IPv4.
  networking.nftables.tables.nat6 = lib.mkIf (cfg.nat66.enable || wanNet6 != null) {
    family = "ip6";
    content = ''
      chain prerouting {
        type nat hook prerouting priority dstnat; policy accept;
        ${dnatRules "ip6" d.wanAddr6 cfg.firewall.forwards.v6}
      }
      chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        ${lib.optionalString (wanNet6 != null) ''
          oifname "${wanIf}" ip6 daddr ${wanNet6} masquerade
        ''}
        ${lib.optionalString cfg.nat66.enable ''
          oifname "${wanIf}" ip6 saddr ${cfg.lan.v6Supernet} ip6 daddr != ${nftSet cfg.trusted.v6} masquerade${
            hairpinMasq "ip6" cfg.lan.v6Net cfg.firewall.forwards.v6
          }
        ''}
      }
    '';
  };
}
