package netbird

// Reflector is a site router that reflects the routes between the sites, next to the hub.
type Reflector struct {
	// Name is the name of the site.
	Name string
	// IP is the NetBird IPv4 address of the router.
	IP string
}

// Config defines the NetBird connection: the output "netbird" of the core infrastructure stack and the reflectors.
type Config struct {
	// Address is the URL of the NetBird management server.
	Address string
	// PAT is the personal access token for the NetBird API (secret).
	PAT string
	// HubIP is the NetBird IPv4 address of the hub (its EVPN VTEP).
	HubIP string
	// BackboneGroup is the ID of the NetBird group the site routers join.
	BackboneGroup string
	// Reflectors are the site routers that reflect the routes between the sites (looked up in NetBird).
	Reflectors []Reflector
}
