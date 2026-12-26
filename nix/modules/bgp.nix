# Routing: BGP (FRR).
# * Own prefixes: originate4/6, publicV6, announced loopbacks and WAN nets.
# * Policy, strict by default: announce only own prefixes (PEER-OUT); accept only
#   accept4/6 and never own prefixes or their more-specifics (PEER-IN). Per neighbor
#   inPolicy/outPolicy can be allow-all or deny-all.
# * A strict neighbor on the LAN (e.g. a k8s cluster) may announce parts of the site's publicV6
#   (SITE6), which win over the blackhole, but no other public range (GLOBAL6). The mesh only sees the whole prefix; the router
#   decides where inside the site it goes (policy rule: evpn.nix).
# * EVPN (devices: evpn.nix): iBGP l2vpn-evpn to the hub. Own prefixes are leaked into the
#   L3VNI VRF (MESH-OUT), remote ones out of it (PEER-IN, never the NetBird underlay).
#   Leaked IPv4 routes get the LAN address as source (SRC4): their device has no address
#   of the default VRF. IPv6 cannot (the kernel takes the source only from the route's
#   device), so the router's own IPv6 traffic to other sites needs one (e.g. ping -I).
# * Reflectors: the hub and the sites with evpn.reflector (dynamic neighbors: SITES). They only
#   pass on routes; the traffic between the sites is direct.
# * Upstreams (upstreams.nix): only their default route is accepted, and only the VRF uses it
#   (NO-UPSTREAM, MESH-OUT6). There it wins over the hub's; the other sites see it with a lower
#   preference than the hub's (MESH-ADV6), as their last resort.
# * Transit (peer.transit): accepted routes get a marker (large community ASN:0:1) and pass
#   MESH-OUT to the other sites. All other inbound maps and MESH-OUT remove the marker, and
#   routes from the VRF are never leaked back, so nothing learned through the hub returns.
{
  config,
  lib,
  rlib,
  ...
}:
let
  cfg = config.router;
  d = cfg.derived;
  inherit (cfg) bgp;
  inherit (rlib) isV6;
  announced = lib.filter (l: l.announce) cfg.loopbacks;
  own4 =
    bgp.originate4
    ++ lib.optional (d.wanNet4 != null) d.wanNet4
    ++ map (l: "${l.address}/32") (lib.filter (l: !isV6 l.address) announced);
  own6 =
    bgp.originate6
    ++ lib.optional (d.wanNet6 != null) d.wanNet6
    ++ map (p: p.prefix) cfg.publicV6
    ++ map (l: "${l.address}/128") (lib.filter (l: isV6 l.address) announced);
  # The strict neighbors on the LAN: of the public ranges they may only announce parts of publicV6.
  prefixLen = p: lib.toInt (lib.last (lib.splitString "/" p));
  site6 = lib.filter (p: prefixLen p < 128) (map (p: p.prefix) cfg.publicV6);
  onLan = p: p.v6 && p.inPolicy == "strict" && p.iface == d.lanIf;
  # "<list> seq N <action> <prefix> le <max>" lines, numbered from `start` in steps of 10.
  plist =
    kw: name: start: action: max: prefixes:
    lib.concatImapStringsSep "\n" (
      i: n:
      "${kw} ${name} seq ${toString (start + i * 10)} ${action} ${n}${
        lib.optionalString (max != null) " le ${toString max}"
      }"
    ) prefixes;
  ev = cfg.evpn;
  inherit (bgp) peers;
  # The EVPN neighbors we connect to: the hub and the other reflectors.
  evpnPeers = [
    {
      name = "hub";
      address = ev.hubVtep;
    }
  ]
  ++ ev.reflectors;
  inherit (d) anyBfd;
  inherit (bgp) upstreams;
  hasUpstreams = upstreams != [ ];
  upstreamMarker = "${toString bgp.asn}:0:2";
  # Above the hub's default route (100) in the VRF, below it for the other sites.
  ownExitPref = 1000;
  lastResortPref = 10;
  # Prefixes every line of `s` (an empty `s` gives the bare indentation) with `n` spaces.
  indent =
    n: s: lib.concatMapStringsSep "\n" (l: lib.fixedWidthString n " " "" + l) (lib.splitString "\n" s);
  lines = lib.concatStringsSep "\n";
  # Per address family: FRR's name, route-map prefix match, map name suffix, prefix lists
  # (inbound / own), the neighbors using it and the networks announced.
  families = {
    v4 = {
      af = "ipv4";
      match = "ip";
      sfx = "";
      list = "IN4";
      out = "OUT4";
      own = own4;
      ps = lib.filter (p: p.v4) peers;
    };
    v6 = {
      af = "ipv6";
      match = "ipv6";
      sfx = "6";
      list = "IN6";
      out = "OUT6";
      own = own6;
      ps = lib.filter (p: p.v6) peers;
    };
  };
  # The `address-family` block of a family inside `router bgp`.
  afBlock =
    f:
    lines [
      " address-family ${f.af} unicast"
      (indent 2 (lines (map (n: "network ${n}") f.own)))
      (indent 2 (
        lines (
          lib.concatMap (
            p:
            [ "neighbor ${p.address} activate" ]
            ++ lib.optional p.nextHopSelf "neighbor ${p.address} next-hop-self"
            ++ [
              "neighbor ${p.address} route-map ${inMap f.sfx p} in"
              "neighbor ${p.address} route-map ${mapName "PEER-OUT${f.sfx}" p.outPolicy} out"
            ]
          ) f.ps
        )
      ))
      (indent 2 (
        lib.optionalString ev.enable (lines [
          "import vrf ${ev.vrf}"
          "import vrf route-map PEER-IN${f.sfx}"
        ])
      ))
      (indent 2 (lib.optionalString (f.sfx == "6" && hasUpstreams) upstreamAf))
      " exit-address-family"
    ];
  # Upstreams: the sessions, their part of the IPv6 address family and their maps.
  upstreamNeighbors = lib.concatMap (
    u:
    lib.concatMap (
      a:
      [
        "neighbor ${a} remote-as ${toString u.remoteAs}"
        "neighbor ${a} description ${u.name}"
        "neighbor ${a} timers 20 60"
        "neighbor ${a} timers connect 10"
      ]
      ++ lib.optional (!u.enforceFirstAs) "no neighbor ${a} enforce-first-as"
    ) u.addresses
  ) upstreams;
  upstreamAf = lines (
    map (n: "network ${n}") bgp.upstreamNetworks
    ++ [ "table-map NO-UPSTREAM" ]
    ++ lib.concatMap (
      u:
      lib.concatMap (a: [
        "neighbor ${a} activate"
        "neighbor ${a} route-map UPSTREAM-IN-${u.name} in"
        "neighbor ${a} route-map UPSTREAM-OUT-${u.name} out"
        "neighbor ${a} maximum-prefix 10"
      ]) u.addresses
    ) upstreams
  );
  upstreamMaps = lib.optionalString hasUpstreams (
    "\n"
    + lines (
      [
        "ipv6 prefix-list DEFAULT6 seq 10 permit ::/0"
        (plist "ipv6 prefix-list" "PUBLIC6" 0 "permit" null bgp.upstreamNetworks)
        "bgp large-community-list standard UPSTREAM seq 5 permit ${upstreamMarker}"
      ]
      ++ map (u: ''
        route-map UPSTREAM-IN-${u.name} permit 10
         match ipv6 address prefix-list DEFAULT6
         set local-preference ${toString u.localPref}
         set large-community ${upstreamMarker}
        exit
        route-map UPSTREAM-OUT-${u.name} permit 10
         match ipv6 address prefix-list PUBLIC6${
           lib.optionalString (
             u.prepend > 0
           ) "\n set as-path prepend ${lib.concatStringsSep " " (lib.replicate u.prepend (toString bgp.asn))}"
         }
        exit'') upstreams
      ++ [
        ''
          route-map NO-UPSTREAM deny 10
           match large-community UPSTREAM
          exit
          route-map NO-UPSTREAM permit 20
          exit
          route-map MESH-OUT6 permit 5
           match ipv6 address prefix-list DEFAULT6
           match large-community UPSTREAM
           set local-preference +${toString ownExitPref}
          exit
          route-map MESH-ADV6 permit 10
           match ipv6 address prefix-list DEFAULT6
           match large-community UPSTREAM
           set local-preference ${toString lastResortPref}
          exit
          route-map MESH-ADV6 permit 20
          exit''
      ]
    )
  );
  marker = "${toString bgp.asn}:0:1";
  hasTransit = lib.any (p: p.transit) peers;
  # Removes the transit marker from a route (inbound from non-transit neighbors, into EVPN).
  strip = lib.optionalString hasTransit "\n set large-comm-list TRANSIT delete";
  # Inbound map of a neighbor; `sfx` is "" (IPv4) or "6".
  inMap =
    sfx: p:
    if p.inPolicy == "deny-all" then
      "DENY-ALL"
    else if sfx == "6" && onLan p then
      "PEER-IN6-LAN${lib.optionalString p.transit "-TRANSIT"}"
    else if p.transit then
      "PEER-IN${sfx}-TRANSIT"
    else if p.inPolicy == "allow-all" then
      if hasTransit then "ALLOW-ALL-IN" else "ALLOW-ALL"
    else
      "PEER-IN${sfx}";
  # Strict inbound maps and the leak into the VRF of a family; the transit parts only when a
  # neighbor uses them.
  familyMaps =
    {
      sfx,
      match,
      list,
      out,
      ...
    }:
    let
      fam = match;
    in
    ''
      route-map PEER-IN${sfx} permit 10
       match ${fam} address prefix-list ${list}${strip}
      exit
      route-map PEER-OUT${sfx} permit 10
       match ${fam} address prefix-list ${out}
      exit${lib.optionalString hasTransit ''

        route-map PEER-IN${sfx}-TRANSIT permit 10
         match ${fam} address prefix-list ${list}
         set large-community ${marker} additive
        exit''}${lib.optionalString ev.enable ''

        route-map MESH-OUT${sfx} permit 10
         match ${fam} address prefix-list ${out}
        exit''}${
        lib.optionalString (ev.enable && hasTransit) ''

          route-map MESH-OUT${sfx} permit 20
           match large-community TRANSIT
           match ${fam} address prefix-list ${list}${strip}
          exit''
      }'';

  # Inbound maps of the LAN neighbors: parts of publicV6, no other public range (it belongs to
  # another site), and the private ones of accept6.
  lanMaps = lib.optionalString (lib.any onLan peers) (
    "\n"
    + lines (
      lib.optional (site6 != [ ]) (
        lib.concatImapStringsSep "\n" (
          i: p: "ipv6 prefix-list SITE6 seq ${toString (i * 10)} permit ${p} ge ${toString (prefixLen p + 1)}"
        ) site6
      )
      ++ [ "ipv6 prefix-list GLOBAL6 seq 10 permit 2000::/3 le 128" ]
      ++ map (
        transit:
        let
          name = "PEER-IN6-LAN${lib.optionalString transit "-TRANSIT"}";
        in
        lib.optionalString (site6 != [ ]) ''
          route-map ${name} permit 5
           match ipv6 address prefix-list SITE6${strip}
          exit
        ''
        + ''
          route-map ${name} deny 7
           match ipv6 address prefix-list GLOBAL6
          exit
          route-map ${name} permit 10
           match ipv6 address prefix-list IN6${
             if transit then "\n set large-community ${marker} additive" else strip
           }
          exit''
      ) (lib.unique (map (p: p.transit) (lib.filter onLan peers)))
    )
  );

  mapName =
    strict: pol:
    if pol == "strict" then
      strict
    else if pol == "allow-all" then
      "ALLOW-ALL"
    else
      "DENY-ALL";
  allPolicies = lib.concatMap (p: [
    p.inPolicy
    p.outPolicy
  ]) peers;
  # A multihop session starts from the static WAN address of the peer's family.
  updateSource = p: if isV6 p.address then d.wanAddr6 else d.wanAddr4;
  # Only emitted when some neighbor uses them (keeps the strict-only output minimal).
  extraMaps =
    lib.optionalString (lib.elem "allow-all" allPolicies) "\n    route-map ALLOW-ALL permit 100\n    exit"
    + lib.optionalString (lib.elem "deny-all" allPolicies) "\n    route-map DENY-ALL deny 100\n    exit"
    + lib.optionalString (
      hasTransit && lib.any (p: p.inPolicy == "allow-all") peers
    ) "\n    route-map ALLOW-ALL-IN permit 100${strip}\n    exit";
in
lib.mkIf bgp.enable {
  assertions = [
    {
      assertion = lib.all (p: p.multihop == null || updateSource p != null) peers;
      message = "router.bgp: a multihop peer uses the static WAN address of its family as update-source; set router.wan.v4.address or router.wan.v6.address";
    }
    {
      assertion = lib.all (p: !p.transit || p.inPolicy == "strict") peers;
      message = "router.bgp: a transit peer needs inPolicy = \"strict\" (its routes reach every site)";
    }
    {
      assertion = !hasTransit || ev.enable;
      message = "router.bgp: transit peers need router.evpn (their routes are passed on through it)";
    }
  ];

  services.frr.bgpd.enable = true;
  # A changed config restarts FRR instead of reloading it: `frrinit.sh reload` starts a new
  # watchfrr and can only move it back into the service's cgroup on cgroup v1, so on v2
  # systemd waits out its stop timeout (2 min) and kills every daemon. Both reset the BGP
  # sessions; the restart takes seconds.
  systemd.services.frr.reloadIfChanged = lib.mkForce false;
  # FRR's routes and the kernel's l3mdev rule (EVPN) are "foreign" to networkd: a networkd
  # restart (any deploy that changes a unit) must not remove them.
  systemd.network.config.networkConfig = {
    ManageForeignRoutes = false;
    ManageForeignRoutingPolicyRules = false;
  };
  services.frr.bfdd.enable = anyBfd;

  # `ip nht resolve-via-default` is only emitted for multihop peers (their address
  # is reachable only via the default route).
  # `no zebra nexthop kernel enable`: routes carry their nexthops inline instead of kernel
  # nexthop groups. networkd deletes foreign nexthop objects when it (re)configures a link
  # (systemd < 256 unconditionally), the kernel drops every route using them and zebra only
  # re-creates the group, not the routes; inline routes are kept by ManageForeignRoutes=no.
  services.frr.config = ''
    frr defaults traditional
    no zebra nexthop kernel enable
    ${lib.optionalString (lib.any (p: p.multihop != null) peers) "ip nht resolve-via-default"}
    !

    ${plist "ip prefix-list" "OUT4" 0 "permit" null own4}
    ${lib.optionalString ev.enable "ip prefix-list IN4 seq 5 deny ${ev.underlay4} le 32"}
    ${plist "ip prefix-list" "IN4" 0 "deny" 32 own4}
    ${plist "ip prefix-list" "IN4" 1000 "permit" 32 bgp.accept4}
    ${plist "ipv6 prefix-list" "OUT6" 0 "permit" null own6}
    ${plist "ipv6 prefix-list" "IN6" 0 "deny" 128 own6}
    ${plist "ipv6 prefix-list" "IN6" 1000 "permit" 128 bgp.accept6}
    !
    ${lib.optionalString hasTransit "bgp large-community-list standard TRANSIT seq 5 permit ${marker}"}
    ${familyMaps families.v4}
    ${familyMaps families.v6}${extraMaps}${lanMaps}${upstreamMaps}
    !
    ${lib.optionalString ev.enable ''
      route-map SRC4 permit 10
       set src ${d.lanAddr4}
      exit
      ip protocol bgp route-map SRC4
      !''}
    ${lib.optionalString ev.enable (lines [
      "vrf ${ev.vrf}"
      " vni ${toString ev.vni}"
      "exit-vrf"
      "!"
    ])}
    router bgp ${toString bgp.asn}
     bgp router-id ${bgp.routerId}
     no bgp default ipv4-unicast
    ${indent 1 (
      lines (
        lib.concatMap (
          p:
          [
            "neighbor ${p.address} remote-as ${toString p.remoteAs}"
            "neighbor ${p.address} description ${p.name}"
          ]
          ++ lib.optional (p.iface != null) "neighbor ${p.address} interface ${p.iface}"
          ++ lib.optional p.disableConnectedCheck "neighbor ${p.address} disable-connected-check"
          ++ lib.optionals (p.multihop != null) [
            "neighbor ${p.address} ebgp-multihop ${toString p.multihop}"
            "neighbor ${p.address} update-source ${updateSource p}"
          ]
          ++ lib.optional p.bfd "neighbor ${p.address} bfd"
        ) peers
        ++ upstreamNeighbors
      )
    )}
     ${lib.optionalString ev.enable "${indent 1 (
       lines (
         lib.optionals ev.reflector [
           "neighbor SITES peer-group"
           "neighbor SITES remote-as internal"
           "neighbor SITES description site-evpn"
           "neighbor SITES timers 10 30"
           "bgp listen range ${ev.underlay4} peer-group SITES"
           "bgp listen limit 64"
         ]
         ++ lib.concatMap (p: [
           "neighbor ${p.address} remote-as internal"
           "neighbor ${p.address} description ${p.name}-evpn"
           "neighbor ${p.address} update-source ${cfg.transport.netbird.iface}"
           "neighbor ${p.address} timers 10 30"
           "neighbor ${p.address} timers connect 10"
         ]) evpnPeers
       )
     )}"}
     !
    ${afBlock families.v4}
     !
    ${afBlock families.v6}
     ${lib.optionalString ev.enable ''
       !
        address-family l2vpn evpn
       ${indent 2 (
         lines (
           lib.optionals ev.reflector [
             "neighbor SITES activate"
             "neighbor SITES route-reflector-client"
             "neighbor SITES maximum-prefix 1000"
           ]
           ++ map (p: "neighbor ${p.address} activate") evpnPeers
         )
       )}
         advertise-all-vni
        exit-address-family''}
    exit
    ${lib.optionalString ev.enable ''
      !
      router bgp ${toString bgp.asn} vrf ${ev.vrf}
       bgp router-id ${bgp.routerId}
       !
       address-family ipv4 unicast
        import vrf default
        import vrf route-map MESH-OUT
       exit-address-family
       !
       address-family ipv6 unicast
        import vrf default
        import vrf route-map MESH-OUT6
       exit-address-family
       !
       address-family l2vpn evpn
        advertise ipv4 unicast
        advertise ipv6 unicast${lib.optionalString hasUpstreams " route-map MESH-ADV6"}
       exit-address-family
      exit''}
    ${lib.optionalString anyBfd "!\n    bfd\n    exit"}
  '';
}
