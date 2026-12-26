package site

// BGPConfig defines the BGP configuration for a site.
type BGPConfig struct {
	// Enabled indicates whether BGP runs on the site; EVPN needs it.
	Enabled *bool `yaml:"enabled,omitempty"`
	// ASN is the Autonomous System Number for the site.
	ASN int `yaml:"asn"`
	// Peers is a list of BGP peers for the site.
	Peers []*BGPPeerConfig `yaml:"peers,omitempty"`
	// Upstreams is the list of the site's own upstreams; only the additional routable networks use them.
	Upstreams []*UpstreamConfig `yaml:"upstreams,omitempty"`
	// UpstreamNetworks is the list of networks announced to the upstreams.
	UpstreamNetworks []string `yaml:"upstreamNetworks,omitempty"`
	// EVPN is the EVPN configuration for the site.
	EVPN *EVPNConfig `yaml:"evpn,omitempty"`
}

// BGPPeerConfig defines the configuration for a BGP peer.
type BGPPeerConfig struct {
	// Name is the name of the BGP peer.
	Name string `yaml:"name"`
	// Address is the IP address of the BGP peer.
	Address string `yaml:"address"`
	// RemoteASN is the Autonomous System Number of the BGP peer.
	RemoteASN int `yaml:"remoteAs"`
	// Interface is the interface used to connect to the BGP peer.
	Interface *string `yaml:"interface,omitempty"`
	// BFD indicates whether BFD is enabled for the BGP peer.
	BFD *bool `yaml:"bfd,omitempty"`
	// DisableConnectedCheck indicates whether to disable the connected check for the BGP peer.
	DisableConnectedCheck *bool `yaml:"disableConnectedCheck,omitempty"`
	// NextHopSelf indicates whether to set the next hop to self for routes advertised to the BGP peer.
	NextHopSelf *bool `yaml:"nextHopSelf,omitempty"`
	// Multihop is the eBGP multihop TTL for a peer that is not directly connected.
	Multihop *int `yaml:"multihop,omitempty"`
	// V4 indicates whether IPv4 unicast is activated on the BGP peer.
	V4 *bool `yaml:"v4,omitempty"`
	// V6 indicates whether IPv6 unicast is activated on the BGP peer.
	V6 *bool `yaml:"v6,omitempty"`
	// InPolicy is the inbound policy for routes received from the BGP peer ("strict", "allow-all", "deny-all").
	InPolicy *string `yaml:"inPolicy,omitempty"`
	// OutPolicy is the outbound policy for routes advertised to the BGP peer ("strict", "allow-all", "deny-all").
	OutPolicy *string `yaml:"outPolicy,omitempty"`
	// Transit indicates whether every route accepted from the BGP peer is passed on to the other sites through
	// EVPN (needs the "strict" InPolicy and EVPN; never for a peer that is itself a site).
	Transit *bool `yaml:"transit,omitempty"`
}

// EVPNConfig defines the EVPN configuration for a site.
type EVPNConfig struct {
	// Enabled indicates whether EVPN is enabled for the site; it needs NetBird.
	Enabled *bool `yaml:"enabled,omitempty"`
	// Reflector indicates whether the site's router reflects the routes between the sites too, next to the hub: every
	// other site gets a session to it once it is enrolled in NetBird (its address is looked up; default: false).
	Reflector *bool `yaml:"reflector,omitempty"`
	// Egress is the Internet egress of exposed services through an own upstream or the hub.
	Egress *EgressConfig `yaml:"egress,omitempty"`
}

// EgressConfig defines the Internet egress of the exposed services of a site: the provider drops sources of the
// public prefixes, so their packets leave through an own upstream or the hub (default route of the EVPN VRF; needs the hub's egress).
type EgressConfig struct {
	// Enabled indicates whether the egress is enabled.
	Enabled *bool `yaml:"enabled,omitempty"`
	// Sources is the list of source prefixes, inside the additional routable networks; unset: all of them.
	Sources []string `yaml:"sources,omitempty"`
}
