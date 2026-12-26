package site_test

import (
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/muhlba91/homelab-router-infrastructure/pkg/model/config/site"
)

// upstreamSite returns a valid site with an upstream and a second one on the same tunnel.
func upstreamSite(t *testing.T) *site.Config {
	t.Helper()

	c := parse(t)
	c.Transport = &site.TransportConfig{NetBird: &site.NetBirdConfig{Enabled: ptr(true)}}
	c.BGP = &site.BGPConfig{
		ASN:              64512,
		EVPN:             &site.EVPNConfig{Enabled: ptr(true), Egress: &site.EgressConfig{Enabled: ptr(true)}},
		UpstreamNetworks: []string{"2001:db8::/48"},
		Upstreams: []*site.UpstreamConfig{
			{
				Name: "a", ASN: 64601, Addresses: []string{"2001:db8:ffff::1"}, InterfaceName: "gre-a",
				GRE: &site.GREConfig{
					RemoteIP: "192.0.2.1", TunnelIP: "2001:db8:ffff::2/64", LinkLocalIP: "fe80::2/64",
				},
			},
			{Name: "b", ASN: 64602, Addresses: []string{"2001:db8:ffff::3"}, InterfaceName: "gre-a"},
		},
	}
	return c
}

func TestValidateUpstreams(t *testing.T) {
	require.NoError(t, upstreamSite(t).Validate())

	for name, tc := range map[string]struct {
		change func(b *site.BGPConfig)
		want   string
	}{
		"no egress":     {func(b *site.BGPConfig) { b.EVPN.Egress = nil }, "bgp.evpn.egress.enabled"},
		"no networks":   {func(b *site.BGPConfig) { b.UpstreamNetworks = nil }, "bgp.upstreamNetworks"},
		"empty":         {func(b *site.BGPConfig) { b.Upstreams[1] = nil }, "bgp.upstreams[1]"},
		"no asn":        {func(b *site.BGPConfig) { b.Upstreams[0].ASN = 0 }, "name, asn and addresses"},
		"same name":     {func(b *site.BGPConfig) { b.Upstreams[1].Name = "a" }, "listed twice"},
		"name":          {func(b *site.BGPConfig) { b.Upstreams[0].Name = "Transit_A" }, "must only contain"},
		"address":       {func(b *site.BGPConfig) { b.Upstreams[0].Addresses[0] = "2001:DB8:ffff::1" }, "short form"},
		"interface":     {func(b *site.BGPConfig) { b.Upstreams[0].InterfaceName = "wan0" }, "is not gre-"},
		"no tunnel":     {func(b *site.BGPConfig) { b.Upstreams[1].InterfaceName = "gre-b" }, "has no gre tunnel"},
		"two tunnels":   {func(b *site.BGPConfig) { b.Upstreams[1].GRE = b.Upstreams[0].GRE }, "has two tunnels"},
		"localPref":     {func(b *site.BGPConfig) { b.Upstreams[0].LocalPref = ptr(0) }, "localPref"},
		"prepend":       {func(b *site.BGPConfig) { b.Upstreams[0].Prepend = ptr(11) }, "prepend"},
		"gre addresses": {func(b *site.BGPConfig) { b.Upstreams[0].GRE.RemoteIP = "" }, "remoteIp"},
		"gre type":      {func(b *site.BGPConfig) { b.Upstreams[0].GRE.Type = ptr("ipip") }, "gre.type"},
		"gre mtu":       {func(b *site.BGPConfig) { b.Upstreams[0].GRE.MTU = ptr(1500) }, "gre.mtu"},
	} {
		t.Run(name, func(t *testing.T) {
			c := upstreamSite(t)
			tc.change(c.BGP)
			err := c.Validate()
			require.Error(t, err)
			assert.Contains(t, err.Error(), tc.want)
		})
	}
}
