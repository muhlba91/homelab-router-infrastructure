# Vars schema: BGP, the NetBird underlay, EVPN, and the internal list of mesh interfaces.
{ config, lib, ... }:
let
  inherit (lib) mkOption types;
  inherit (import ./types.nix { inherit lib; })
    str
    strD
    bool
    nullable
    typed
    typedD
    ip4
    ip6
    cidr4
    cidr6
    mtu
    ;

  policy = types.enum [
    "strict"
    "allow-all"
    "deny-all"
  ];

  bgpPeer = types.submodule {
    options = {
      name = str "Description of the neighbor (also used in FRR).";
      address = typed (types.either ip4 ip6) "Neighbor address (the session runs to this address).";
      remoteAs = mkOption {
        type = types.either types.ints.positive (
          types.enum [
            "internal"
            "external"
          ]
        );
        description = "Remote AS number, `internal` (iBGP) or `external` (any other AS).";
      };
      iface = nullable types.str "Bind the neighbor to this interface (`neighbor X interface IF`), e.g. the LAN for a link-local peer.";
      bfd = bool false "Enable BFD for this neighbor.";
      disableConnectedCheck = bool false "`neighbor X disable-connected-check`.";
      nextHopSelf = bool false "`neighbor X next-hop-self` in the activated families.";
      multihop = nullable (types.ints.between 1 255) "eBGP multihop TTL (also sets update-source to the static WAN address of the peer's family); null = directly connected.";
      v4 = bool true "Activate IPv4 unicast on this neighbor.";
      v6 = bool true "Activate IPv6 unicast on this neighbor.";
      inPolicy = mkOption {
        type = policy;
        default = "strict";
        description = "Routes accepted from this neighbor. `strict`: only router.bgp.accept4/accept6 (any length), never our own originated prefixes or parts of them. From a neighbor on the LAN (`iface`) parts of the site's publicV6 are accepted, and no other public IPv6 range; `allow-all`: everything; `deny-all`: nothing.";
      };
      outPolicy = mkOption {
        type = policy;
        default = "strict";
        description = "Routes announced to this neighbor. `strict`: only router.bgp.originate4/6 and the other own prefixes (loopbacks, announced WAN networks, publicV6); `allow-all`: everything; `deny-all`: nothing.";
      };
      transit = bool false "Pass the routes accepted from this neighbor on to the other sites through EVPN (e.g. a k8s cluster with changing prefixes). Needs inPolicy `strict` and router.evpn. Never for a neighbor that is itself a site (a loop).";
    };
  };

  upstream = types.submodule {
    options = {
      name = mkOption {
        type = types.strMatching "[a-z0-9-]+";
        description = "Name of the upstream (unique; part of its route maps).";
      };
      addresses = mkOption {
        type = types.nonEmptyListOf ip6;
        description = "BGP neighbor addresses on the tunnel.";
      };
      remoteAs = mkOption {
        type = types.ints.positive;
        description = "AS number of the upstream.";
      };
      iface = mkOption {
        type = types.strMatching "gre-[a-z0-9-]{1,11}";
        description = "Interface of the tunnel; without `gre`, the tunnel of another upstream.";
      };
      localPref =
        typedD (types.ints.between 1 1000) 100
          "Preference of its default route among the own upstreams (the highest is used). Every own upstream is preferred over the hub.";
      prepend =
        typedD (types.ints.between 0 10) 0
          "Times the own ASN is prepended to the announced networks (less incoming traffic).";
      enforceFirstAs = bool true "Reject paths that do not start with the ASN of the upstream; off for route servers.";
      gre = mkOption {
        type = types.nullOr (
          types.submodule {
            options = {
              remote = typed ip4 "Tunnel endpoint of the upstream.";
              address = typed cidr6 "Address on the tunnel.";
              linkLocal = typed cidr6 "Link-local address on the tunnel.";
              type = mkOption {
                type = types.enum [
                  "gre"
                  "gretap"
                ];
                default = "gre";
                description = "Kind of the tunnel: `gre` (layer 3) or `gretap` (layer 2, e.g. an exchange).";
              };
              key = nullable types.ints.positive "GRE key; null = none.";
              mtu = typedD (types.ints.between 1280 1476) 1472 "MTU of the tunnel in bytes.";
            };
          }
        );
        default = null;
        description = "The GRE tunnel over the WAN's IPv4; null = the tunnel of another upstream (`iface`).";
      };
    };
  };
in
{
  options.router = {
    bgp = {
      enable = bool true ''
        Run BGP (FRR). Off: no routing daemon, no BGP firewall rules; EVPN needs it on.
      '';
      asn = mkOption {
        type = types.ints.positive;
        description = "Local AS.";
      };
      routerId = typed ip4 "BGP router-id (explicit, unique; also the source of the EVPN router MAC).";
      originate4 = typedD (types.listOf cidr4) [ ] "IPv4 prefixes to announce (must exist in the RIB).";
      originate6 = typedD (types.listOf cidr6) [ ] "IPv6 prefixes to announce (must exist in the RIB).";
      accept4 = typedD (types.listOf cidr4) [
        "10.0.0.0/8"
      ] "IPv4 ranges (and all their more-specifics) accepted by the `strict` inbound policy.";
      accept6 = typedD (types.listOf cidr6) [
        "fc00::/7"
        "2001:678:dc0::/48"
      ] "IPv6 ranges (and all their more-specifics) accepted by the `strict` inbound policy.";
      peers = mkOption {
        type = types.listOf bgpPeer;
        default = [ ];
        description = "BGP neighbors.";
      };
      upstreams = mkOption {
        type = types.listOf upstream;
        default = [ ];
        description = ''
          Own upstreams of the site (modules/upstreams.nix): they get upstreamNetworks announced
          and give a default route. Only the egress sources use it, before the hub's
          (evpn.egress.sources); all other traffic keeps the default route of the site's provider.
          Without a working upstream, the hub is the exit again.
        '';
      };
      upstreamNetworks =
        typedD (types.listOf cidr6) [ ]
          "Networks announced to the upstreams (e.g. the /48 of all sites).";
    };

    transport.netbird = {
      enable = bool false "NetBird client: the encrypted underlay (overlay IPs) that EVPN/VXLAN runs over.";
      managementUrl = str "NetBird management URL (only used for the first login; then stored in the client state).";
      iface = strD "wt0" "Interface name.";
      port = typedD types.port 51820 "Local WireGuard port (opened on the WAN for direct connections).";
      mtu = typedD mtu 1420 "Interface MTU (VXLAN on top gets 50 bytes less).";
      enforcePolicies = bool true ''
        NetBird's firewall enforces the access policies (groups/policies in NetBird) on
        traffic arriving through the overlay: only peers a policy allows reach this router.
        NetBird then owns that interface: it inserts `iifname wt0 accept` at the top of our
        input/forward chains (and re-inserts it within a minute after an nftables reload),
        so our own wt0 rules only apply while NetBird is down. Off: everyone in the overlay
        reaches everything our nftables allows on wt0.
      '';
    };

    evpn = {
      enable = bool false ''
        EVPN/L3VNI over the NetBird underlay (needs transport.netbird): VRF + VXLAN + iBGP
        to the hub (and to further reflectors), which reflects the routes between the sites
        (modules/evpn.nix, bgp.nix).
      '';
      hubVtep = typed ip4 "The hub's NetBird overlay IPv4 (its VTEP and an EVPN neighbor).";
      reflectors = mkOption {
        type = types.listOf (
          types.submodule {
            options = {
              name = str "Name of the site (part of the neighbor's description).";
              address = typed ip4 "NetBird overlay IPv4 of the router.";
            };
          }
        );
        default = [ ];
        description = "The other site routers that reflect the routes between the sites (their evpn.reflector), next to the hub: without the hub, the sites still reach each other.";
      };
      reflector = bool false "Reflect the routes between the sites too, next to the hub: accept EVPN sessions from the NetBird range.";
      underlay4 =
        typedD cidr4 "10.253.0.0/16"
          "NetBird IPv4 network range: VXLAN (and on a reflector BGP) accepted from it, never learned through the overlay.";
      vrf = strD "mesh" "VRF that carries the L3VNI (the LAN stays in the default VRF; routes are leaked).";
      vni =
        typedD (types.ints.between 1 16777215) 50001
          "VXLAN network identifier of the L3VNI. Must match the hub.";
      table = typedD types.ints.positive 1001 "Kernel routing table of the VRF.";
      mtu = mkOption {
        type = mtu;
        default = config.router.transport.netbird.mtu - config.router.derived.vxlanOverhead;
        defaultText = lib.literalExpression "router.transport.netbird.mtu - 50";
        description = "MTU of the VXLAN path: at most the NetBird MTU minus the 50 bytes VXLAN adds.";
      };
      egress = {
        enable = bool false ''
          Internet egress of exposed services through an own upstream or the hub (which must originate a default route into the mesh): the
          provider of the site drops sources of the public prefixes, so their packets use the
          default route of the mesh table unless a more specific route
          exists. Everything else keeps the site's default route.
        '';
        sources = mkOption {
          type = types.listOf cidr6;
          default = map (p: p.prefix) config.router.publicV6;
          defaultText = lib.literalExpression "map (p: p.prefix) router.publicV6";
          description = "Source prefixes of the egress, inside router.publicV6 (e.g. only the pool of a cluster's load balancers).";
        };
      };
      recovery = {
        enable = bool true ''
          Restart the NetBird client when the hub is lost and stays lost: a client can stay in
          `Connecting` (offers sent, none answered) after its server was unreachable for a
          while, and does not recover by itself. A check runs every minute and restarts the
          client only when the BGP session to the hub has not been Established for `after`
          minutes and the hub's overlay address does not answer a ping (so a healthy tunnel
          is never touched), only while the NetBird server answers (a restarted client needs
          it, and the tunnels to the other sites would be lost too), at most once per `cooldown` minutes.
        '';
        after =
          typedD types.ints.positive 5
            "Minutes without an Established hub session and without a ping answer, while the NetBird server answers, before the client is restarted.";
        cooldown = typedD types.ints.positive 15 "Minimum minutes between two restarts.";
      };
    };

    # Internal: filled by modules, not by vars.
    mesh.interfaces = mkOption {
      type = types.listOf types.str;
      default = [ ];
      internal = true;
      description = "Interfaces where routed traffic from other sites enters (firewall zone `mesh`; set by modules/evpn.nix).";
    };
  };
}
