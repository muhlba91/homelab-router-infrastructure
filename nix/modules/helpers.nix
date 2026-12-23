# Small pure helpers shared by the modules (`rlib` module argument).
{ lib, ... }:
{
  _module.args.rlib = rec {
    addr = cidr: builtins.head (lib.splitString "/" cidr);
    # Quad9 resolvers (filtered, DNSSEC, no ECS): the router's fallback and AdGuard's bootstrap.
    quad9 = {
      v4 = [
        "9.9.9.10"
        "149.112.112.10"
      ];
      v6 = [
        "2620:fe::10"
        "2620:fe::fe:10"
      ];
    };
    # Authoritative servers (ns-cloud-c1 to c4) of the Cloud DNS zone that holds the sites' domains.
    # AdGuard asks them directly: through Quad9, 15 to 25% of the lookups for a name that does
    # not exist in the zone fail (SERVFAIL, or an empty answer that resolvers of musl stop at).
    cloudDnsZone = {
      name = "internal.muehlbachler.io";
      servers = [
        "216.239.32.108"
        "216.239.34.108"
        "216.239.36.108"
        "216.239.38.108"
      ];
    };
    quote = map (s: ''"${s}"'');
    nftSet = l: "{ ${lib.concatStringsSep ", " l} }";
    isV6 = a: lib.hasInfix ":" a;
    # The files of a system that only a reboot activates (a changed one means: reboot).
    bootFiles = [
      "kernel"
      "initrd"
      "kernel-modules"
    ];
    # Powers of two (nixpkgs lib has no pow).
    pow2 = n: lib.foldl (a: _: a * 2) 1 (lib.genList (x: x) n);
    # Network of an IPv4 CIDR ("10.50.0.1/31" -> "10.50.0.0/31").
    network4 =
      cidr:
      let
        parts = lib.splitString "/" cidr;
        len = lib.toInt (builtins.elemAt parts 1);
        ip = lib.foldl (acc: o: acc * 256 + lib.toInt o) 0 (lib.splitString "." (builtins.head parts));
        net = ip - lib.mod ip (pow2 (32 - len));
        octet = i: toString (lib.mod (net / pow2 (8 * (3 - i))) 256);
      in
      "${lib.concatMapStringsSep "." octet (lib.range 0 3)}/${toString len}";
    # Whether an IPv4 address lies inside a CIDR ("10.0.0.5" in "10.0.0.0/24").
    within4 =
      outer: ip:
      let
        len = builtins.elemAt (lib.splitString "/" outer) 1;
      in
      network4 "${ip}/${len}" == network4 outer;
    # Network of an IPv6 CIDR, uncompressed ("fd80:8a2:fd5a::1/127" -> "fd80:8a2:fd5a:0:0:0:0:0/127").
    network6 =
      cidr:
      let
        p = lib.network.ipv6.fromString cidr;
        group =
          i: g:
          let
            host = 16 - lib.min 16 (lib.max 0 (p.prefixLength - 16 * i));
            v = lib.fromHexString g;
          in
          lib.toLower (lib.toHexString (v - lib.mod v (pow2 host)));
      in
      "${lib.concatStringsSep ":" (lib.imap0 group (lib.splitString ":" p.address))}/${toString p.prefixLength}";
    # Whether an IPv6 CIDR lies inside another ("2001:db8:0:1::/64" in "2001:db8::/48").
    within6 =
      outer: inner:
      let
        len = cidr: lib.toInt (builtins.elemAt (lib.splitString "/" cidr) 1);
      in
      len inner >= len outer && network6 "${addr inner}/${toString (len outer)}" == network6 outer;
  };
}
