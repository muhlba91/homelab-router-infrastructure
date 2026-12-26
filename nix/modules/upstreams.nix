# Own upstreams of the site: the GRE tunnels and the exit for sources of the public prefixes.
# BGP: bgp.nix, the default route stays in the mesh table. Firewall: firewall.nix.
{
  config,
  lib,
  rlib,
  ...
}:
let
  cfg = config.router;
  inherit (cfg) wan;
  inherit (cfg.bgp) upstreams;
  tunnels = lib.filter (u: u.gre != null) upstreams;
  wanUnit = if wan.vlan == null then "10-wan" else "11-wan";
  tunnelNames = map (u: u.iface) tunnels;
in
lib.mkIf (cfg.bgp.enable && upstreams != [ ]) {
  assertions = [
    {
      assertion = cfg.evpn.enable && cfg.evpn.egress.enable;
      message = "router.bgp.upstreams needs router.evpn.egress (only the public prefixes use an upstream)";
    }
    {
      assertion = cfg.bgp.upstreamNetworks != [ ];
      message = "router.bgp.upstreams needs router.bgp.upstreamNetworks (nothing would be announced)";
    }
    {
      assertion = lib.all (p: lib.any (n: rlib.within6 n p.prefix) cfg.bgp.upstreamNetworks) cfg.publicV6;
      message = "router.bgp.upstreamNetworks must contain every prefix of router.publicV6 (the firewall would drop its traffic to the upstreams)";
    }
    {
      assertion = lib.all (n: lib.any (t: rlib.within6 t n) cfg.trusted.v6) cfg.bgp.upstreamNetworks;
      message = "router.bgp.upstreamNetworks must lie inside router.trusted.v6 (forged senders are recognized by it)";
    }
    {
      assertion = lib.allUnique tunnelNames;
      message = "router.bgp.upstreams: two tunnels have the same iface";
    }
    {
      assertion = lib.all (u: lib.elem u.iface tunnelNames) upstreams;
      message = "router.bgp.upstreams: an upstream without gre needs the iface of another one's tunnel";
    }
    {
      assertion = lib.allUnique (map (u: "${u.gre.remote} ${toString u.gre.key}") tunnels);
      message = "router.bgp.upstreams: two tunnels to the same remote need different keys";
    }
    {
      assertion = lib.allUnique (
        lib.concatMap (u: u.addresses) upstreams ++ map (p: p.address) cfg.bgp.peers
      );
      message = "router.bgp: two neighbors have the same address";
    }
    {
      assertion = lib.allUnique (map (u: u.name) upstreams);
      message = "router.bgp.upstreams: two upstreams have the same name";
    }
  ];

  systemd.network.netdevs = lib.listToAttrs (
    map (
      u:
      lib.nameValuePair "42-${u.iface}" {
        netdevConfig = {
          Kind = u.gre.type;
          Name = u.iface;
          MTUBytes = toString u.gre.mtu;
        };
        tunnelConfig = {
          Local = if cfg.derived.wanAddr4 == null then "dhcp4" else cfg.derived.wanAddr4;
          Remote = u.gre.remote;
          TTL = 255;
        }
        // lib.optionalAttrs (u.gre.key != null) { Key = u.gre.key; };
      }
    ) tunnels
  );
  systemd.network.networks = {
    ${wanUnit}.networkConfig.Tunnel = tunnelNames;
    # the announced networks must exist in the main table: unknown parts end here
    "05-lo" = {
      matchConfig.Name = "lo";
      routes = map (n: {
        Destination = n;
        Type = "blackhole";
      }) cfg.bgp.upstreamNetworks;
    };
  }
  // lib.listToAttrs (
    map (
      u:
      lib.nameValuePair "42-${u.iface}" {
        matchConfig.Name = u.iface;
        address = [
          u.gre.address
          u.gre.linkLocal
        ];
        networkConfig = {
          IPv6AcceptRA = false;
          LinkLocalAddressing = "no";
        };
        linkConfig.RequiredForOnline = "no";
      }
    ) tunnels
  );
}
