package site

import (
	"errors"
	"fmt"
	"net/netip"
	"regexp"

	"github.com/muhlba91/pulumi-shared-library/pkg/util/defaults"
)

const (
	// minGREMTU and maxGREMTU are the limits of a tunnel's MTU in bytes: the IPv6 minimum, and 1500 minus the IPv4
	// (20) and GRE (4) headers.
	minGREMTU = 1280
	maxGREMTU = 1476
	// maxPrepend is the maximum number of prepended ASNs.
	maxPrepend = 10
	// maxLocalPref keeps an upstream below the offset the router adds.
	maxLocalPref = 1000
	// defaultGREMTU is the default MTU of a tunnel in bytes.
	defaultGREMTU = 1472
	// defaultLocalPref is the default preference of an upstream.
	defaultLocalPref = 100
)

// UpstreamConfig defines an own upstream of a site (the format of the core infrastructure's neighbor files).
type UpstreamConfig struct {
	// Name is the name of the upstream, unique in the site.
	Name string `yaml:"name"`
	// ASN is the Autonomous System Number of the upstream.
	ASN int `yaml:"asn"`
	// Addresses is the list of its BGP neighbor addresses.
	Addresses []string `yaml:"addresses"`
	// InterfaceName is the name of the GRE interface; without a GRE block, that of another upstream's tunnel.
	InterfaceName string `yaml:"interfaceName"`
	// EnforceFirstAS rejects updates whose AS path does not start with the ASN; false for route servers (default: true).
	EnforceFirstAS *bool `yaml:"enforceFirstAs,omitempty"`
	// LocalPref is the preference of its default route among the own upstreams (default: 100): the highest is used.
	LocalPref *int `yaml:"localPref,omitempty"`
	// Prepend is the number of times the own ASN is prepended to the announced networks (default: 0).
	Prepend *int `yaml:"prepend,omitempty"`
	// GRE is the GRE tunnel to the upstream.
	GRE *GREConfig `yaml:"gre,omitempty"`
}

// GREConfig defines the GRE tunnel of an upstream.
type GREConfig struct {
	// RemoteIP is the IPv4 address of the tunnel endpoint.
	RemoteIP string `yaml:"remoteIp"`
	// TunnelIP is the own address on the tunnel, with its prefix length.
	TunnelIP string `yaml:"tunnelIp"`
	// LinkLocalIP is the own link-local address on the tunnel, with its prefix length.
	LinkLocalIP string `yaml:"linkLocalIp"`
	// Type is the type of the tunnel: "gre" (default) or "gretap".
	Type *string `yaml:"type,omitempty"`
	// Key is the GRE key.
	Key *int `yaml:"key,omitempty"`
	// MTU is the MTU of the tunnel in bytes (default: 1472).
	MTU *int `yaml:"mtu,omitempty"`
}

// validateUpstreams checks the own upstreams and what they depend on.
func (c *Config) validateUpstreams() []error {
	if len(c.BGP.Upstreams) == 0 {
		return nil
	}

	var errs []error
	if !c.UsesEVPN() || c.BGP.EVPN.Egress == nil || !defaults.GetOrDefault(c.BGP.EVPN.Egress.Enabled, false) {
		errs = append(errs, errors.New("bgp.upstreams: needs bgp.evpn.egress.enabled"))
	}
	if len(c.BGP.UpstreamNetworks) == 0 {
		errs = append(errs, errors.New("bgp.upstreams: needs bgp.upstreamNetworks"))
	}

	names, tunnels := map[string]bool{}, map[string]bool{}
	for i, u := range c.BGP.Upstreams {
		if u == nil {
			errs = append(errs, fmt.Errorf("bgp.upstreams[%d]: must not be empty", i))
			continue
		}
		errs = append(errs, u.validate(i)...)
		if names[u.Name] {
			errs = append(errs, fmt.Errorf("bgp.upstreams[%d].name: %q is listed twice", i, u.Name))
		}
		names[u.Name] = true
		if u.GRE != nil {
			if tunnels[u.InterfaceName] {
				errs = append(
					errs,
					fmt.Errorf("bgp.upstreams[%d].interfaceName: %q has two tunnels", i, u.InterfaceName),
				)
			}
			tunnels[u.InterfaceName] = true
		}
	}
	for i, u := range c.BGP.Upstreams {
		if u != nil && !tunnels[u.InterfaceName] {
			errs = append(errs, fmt.Errorf("bgp.upstreams[%d].interfaceName: %q has no gre tunnel", i, u.InterfaceName))
		}
	}

	return errs
}

// validate checks an upstream.
// i: The index of the upstream, for the errors.
func (u *UpstreamConfig) validate(i int) []error {
	var errs []error
	if u.Name == "" || u.ASN == 0 || len(u.Addresses) == 0 {
		errs = append(errs, fmt.Errorf("bgp.upstreams[%d]: name, asn and addresses are required", i))
	}
	if u.Name != "" && !regexp.MustCompile(`^[a-z0-9-]+$`).MatchString(u.Name) {
		errs = append(errs, fmt.Errorf("bgp.upstreams[%d].name: %q must only contain a-z, 0-9 and -", i, u.Name))
	}
	for _, a := range u.Addresses {
		// The health check compares them with the addresses FRR prints.
		if addr, err := netip.ParseAddr(a); err != nil || addr.String() != a {
			errs = append(errs, fmt.Errorf("bgp.upstreams[%d].addresses: %q is not an address in its short form", i, a))
		}
	}
	if !regexp.MustCompile(`^gre-[a-z0-9-]{1,11}$`).MatchString(u.InterfaceName) {
		errs = append(errs, fmt.Errorf(
			"bgp.upstreams[%d].interfaceName: %q is not gre-<name> with at most %d characters",
			i, u.InterfaceName, maxIfaceName,
		))
	}
	if p := defaults.GetOrDefault(u.LocalPref, defaultLocalPref); p < 1 || p > maxLocalPref {
		errs = append(errs, fmt.Errorf("bgp.upstreams[%d].localPref: must be from 1 to %d", i, maxLocalPref))
	}
	if p := defaults.GetOrDefault(u.Prepend, 0); p < 0 || p > maxPrepend {
		errs = append(errs, fmt.Errorf("bgp.upstreams[%d].prepend: must be from 0 to %d", i, maxPrepend))
	}
	if u.GRE != nil {
		errs = append(errs, u.GRE.validate(i)...)
	}

	return errs
}

// validate checks the tunnel of an upstream.
// i: The index of the upstream, for the errors.
func (g *GREConfig) validate(i int) []error {
	var errs []error
	if g.RemoteIP == "" || g.TunnelIP == "" || g.LinkLocalIP == "" {
		errs = append(errs, fmt.Errorf("bgp.upstreams[%d].gre: remoteIp, tunnelIp and linkLocalIp are required", i))
	}
	if t := defaults.GetOrDefault(g.Type, "gre"); t != "gre" && t != "gretap" {
		errs = append(errs, fmt.Errorf("bgp.upstreams[%d].gre.type: %q is not gre or gretap", i, t))
	}
	if m := defaults.GetOrDefault(g.MTU, defaultGREMTU); m < minGREMTU || m > maxGREMTU {
		errs = append(errs, fmt.Errorf("bgp.upstreams[%d].gre.mtu: must be from %d to %d", i, minGREMTU, maxGREMTU))
	}

	return errs
}
