package site_test

import (
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"gopkg.in/yaml.v3"

	"github.com/muhlba91/homelab-router-infrastructure/pkg/model/config/site"
)

// validSite is a site with every required field and nothing else.
const validSite = `
name: site-a
hardware: {profile: qemu, disk: /dev/sda}
network:
  domain: a.example
  wan:
    mac: "00:00:00:00:00:01"
    interface: wan0
    v4: {method: dhcp}
  lan:
    mac: "00:00:00:00:00:02"
    interface: lan0
    v4: {address: 10.0.0.1, netmask: 24, network: 10.0.0.0}
    v6: {address: "fd00::1", netmask: 64, network: "fd00::", supernet: "fd00::/48"}
  trustedNetworks: {}
dhcp:
  v4: {start: 10.0.0.10, end: 10.0.0.20}
  v6: {start: "fd00::10", end: "fd00::20"}
`

func parse(t *testing.T) *site.Config {
	t.Helper()

	var c site.Config
	require.NoError(t, yaml.Unmarshal([]byte(validSite), &c))
	return &c
}

func ptr[T any](v T) *T { return &v }

// zfs returns a mutation that turns the site into a server-zfs site with two disks, then applies change.
func zfs(change func(h *site.HardwareConfig)) func(c *site.Config) {
	return func(c *site.Config) {
		c.Hardware.Profile = "server-zfs"
		c.Hardware.Disk = ""
		c.Hardware.Disks = zfsDisks()
		change(c.Hardware)
	}
}

// zfsDisks returns two valid install disks.
func zfsDisks() []string { return []string{"/dev/disk/by-id/a", "/dev/disk/by-id/b"} }

func TestValidateZFSValid(t *testing.T) {
	c := parse(t)
	zfs(func(*site.HardwareConfig) {})(c)

	require.NoError(t, c.Validate())
}

func TestValidateValid(t *testing.T) {
	require.NoError(t, parse(t).Validate())
}

func TestValidate(t *testing.T) {
	peer := func(c *site.Config, p *site.BGPPeerConfig) {
		c.BGP = &site.BGPConfig{ASN: 64512, Peers: []*site.BGPPeerConfig{p}}
	}
	forwards := func(v4, v6 bool) *site.ForwardConfig {
		entry := []*site.ForwardEntryConfig{{Proto: "tcp", Ports: []int{80}, To: "10.0.0.2"}}
		f := &site.ForwardConfig{}
		if v4 {
			f.V4 = entry
		}
		if v6 {
			f.V6 = entry
		}
		return f
	}
	cases := map[string]struct {
		mutate func(c *site.Config)
		want   string
	}{
		"no hardware":     {func(c *site.Config) { c.Hardware = nil }, "hardware"},
		"no disk":         {func(c *site.Config) { c.Hardware.Disk = "" }, "hardware.disk: required"},
		"no profile":      {func(c *site.Config) { c.Hardware.Profile = "" }, "hardware: profile is required"},
		"disks on qemu":   {func(c *site.Config) { c.Hardware.Disks = zfsDisks() }, "hardware.disks: only for"},
		"bad disk char":   {func(c *site.Config) { c.Hardware.Disk = "/dev/a b" }, "hardware.disk:"},
		"zfs one disk":    {zfs(func(h *site.HardwareConfig) { h.Disks = zfsDisks()[:1] }), "exactly 2"},
		"zfs three disks": {zfs(func(h *site.HardwareConfig) { h.Disks = append(zfsDisks(), "/dev/c") }), "exactly 2"},
		"zfs duplicate":   {zfs(func(h *site.HardwareConfig) { h.Disks = []string{"/dev/a", "/dev/a"} }), "disks[1]"},
		"zfs empty entry": {zfs(func(h *site.HardwareConfig) { h.Disks = []string{"/dev/a", ""} }), "disks[1]"},
		"zfs with disk":   {zfs(func(h *site.HardwareConfig) { h.Disk = "/dev/sda" }), "hardware.disk: not for"},
		"zfs bad char":    {zfs(func(h *site.HardwareConfig) { h.Disks = []string{"/dev/a", `/dev/"b`} }), "disks[1]"},
		"zfs dollar":      {zfs(func(h *site.HardwareConfig) { h.Disks = []string{"/dev/a", "$b"} }), "disks[1]"},
		"zfs backslash":   {zfs(func(h *site.HardwareConfig) { h.Disks = []string{`\a`, "/dev/b"} }), "disks[0]"},
		"no network":      {func(c *site.Config) { c.Network = nil }, "network: required"},
		"no domain":       {func(c *site.Config) { c.Network.Domain = "" }, "network.domain"},
		"no wan":          {func(c *site.Config) { c.Network.WAN = nil }, "network.wan: required"},
		"no wan mac":      {func(c *site.Config) { c.Network.WAN.MAC = "" }, "network.wan: mac"},
		"no wan v4":       {func(c *site.Config) { c.Network.WAN.V4 = nil }, "network.wan.v4"},
		"bad wan method":  {func(c *site.Config) { c.Network.WAN.V4.Method = "pppoe" }, "network.wan.v4.method"},
		"v6 dhcp for v4":  {func(c *site.Config) { c.Network.WAN.V4.Method = "dhcp6" }, "network.wan.v4.method"},
		"static v4 no ip": {func(c *site.Config) { c.Network.WAN.V4.Method = "static" }, "network.wan.v4.address"},
		"static v4 mask": {func(c *site.Config) {
			c.Network.WAN.V4 = &site.WANIPConfig{
				Method:   "static",
				IPConfig: site.IPConfig{Address: ptr("192.0.2.2"), Netmask: ptr(33)},
			}
		}, "network.wan.v4.netmask"},
		"bad wan v6 method": {
			func(c *site.Config) { c.Network.WAN.V6 = &site.WANIPConfig{Method: "dhcp"} },
			"network.wan.v6.method",
		},
		"no lan":            {func(c *site.Config) { c.Network.LAN = nil }, "network.lan: required"},
		"no lan v4":         {func(c *site.Config) { c.Network.LAN.V4 = nil }, "network.lan.v4"},
		"no lan v4 address": {func(c *site.Config) { c.Network.LAN.V4.Address = nil }, "network.lan.v4.address"},
		"no lan v4 netmask": {func(c *site.Config) { c.Network.LAN.V4.Netmask = nil }, "network.lan.v4.netmask"},
		"no lan v6":         {func(c *site.Config) { c.Network.LAN.V6 = nil }, "network.lan.v6"},
		"no supernet":       {func(c *site.Config) { c.Network.LAN.V6.Supernet = "" }, "supernet"},
		"no trusted":        {func(c *site.Config) { c.Network.TrustedNetworks = nil }, "trustedNetworks"},
		"no dhcp":           {func(c *site.Config) { c.DHCP = nil }, "dhcp"},
		"no dhcp v6":        {func(c *site.Config) { c.DHCP.V6 = nil }, "dhcp"},
		"empty pool":        {func(c *site.Config) { c.DHCP.V4.End = "" }, "dhcp.v4"},
		"reservation v4 without mac": {func(c *site.Config) {
			c.DHCP.Reservations = []*site.DHCPReservation{{Hostname: "h", V4: ptr("10.0.0.5")}}
		}, "needs a mac"},
		"reservation v6 without duid": {func(c *site.Config) {
			c.DHCP.Reservations = []*site.DHCPReservation{{Hostname: "h", V6: ptr("fd00::5")}}
		}, "needs a duid"},
		"nil reservation": {
			func(c *site.Config) { c.DHCP.Reservations = []*site.DHCPReservation{nil} },
			"dhcp.reservations[0]",
		},
		"kernel param with quote": {
			func(c *site.Config) { c.Hardware.KernelParams = []string{`a"b`} },
			"kernelParams[0]",
		},
		"kernel param interpolate": {
			func(c *site.Config) { c.Hardware.KernelParams = []string{"${x}"} },
			"kernelParams[0]",
		},
		"nil loopback": {
			func(c *site.Config) { c.Network.Loopbacks = []*site.LoopbackConfig{nil} },
			"loopbacks[0]",
		},
		"nil routable": {func(c *site.Config) {
			c.Network.AdditionalRoutableNetworks = []*site.AdditionalRoutableNetworkConfig{nil}
		}, "additionalRoutableNetworks[0]"},
		"bad forward proto": {func(c *site.Config) {
			c.Firewall = &site.FirewallConfig{Forwards: &site.ForwardConfig{V4: []*site.ForwardEntryConfig{
				{Proto: "icmp", Ports: []int{1}, To: "10.0.0.2"},
			}}}
		}, "firewall.forwards.v4[0].proto"},
		"nil forward": {func(c *site.Config) {
			c.Firewall = &site.FirewallConfig{Forwards: &site.ForwardConfig{V6: []*site.ForwardEntryConfig{nil}}}
		}, "firewall.forwards.v6[0]"},
		"nil service": {func(c *site.Config) {
			c.Firewall = &site.FirewallConfig{Services: map[string]*site.ServiceConfig{"ssh": nil}}
		}, "firewall.services.ssh"},
		"bad service proto": {func(c *site.Config) {
			c.Firewall = &site.FirewallConfig{Services: map[string]*site.ServiceConfig{"x": {Proto: ptr("sctp")}}}
		}, "firewall.services.x.proto"},
		"bridge interface too long": {func(c *site.Config) {
			c.Network.LAN.Bridge = ptr(true)
			c.Network.LAN.Interface = "0123456789"
		}, "network.lan.interface"},
		"hairpin v4 with dhcp wan": {func(c *site.Config) {
			c.Firewall = &site.FirewallConfig{Hairpin: ptr(true), Forwards: forwards(true, false)}
		}, "firewall.hairpin: needs a static network.wan.v4.address for firewall.forwards.v4"},
		"hairpin v6 without wan v6": {func(c *site.Config) {
			c.Firewall = &site.FirewallConfig{Hairpin: ptr(true), Forwards: forwards(false, true)}
		}, "firewall.hairpin: needs a static network.wan.v6.address for firewall.forwards.v6"},
		"no asn":          {func(c *site.Config) { c.BGP = &site.BGPConfig{} }, "bgp.asn"},
		"peer incomplete": {func(c *site.Config) { peer(c, &site.BGPPeerConfig{Name: "p"}) }, "bgp.peers[0]"},
		"bad peer policy": {func(c *site.Config) {
			peer(c, &site.BGPPeerConfig{Name: "p", Address: "10.0.0.9", RemoteASN: 1, InPolicy: ptr("any")})
		}, "inPolicy"},
		"evpn without netbird": {func(c *site.Config) {
			c.BGP = &site.BGPConfig{ASN: 1, EVPN: &site.EVPNConfig{Enabled: ptr(true)}}
		}, "bgp.evpn"},
		"reflector without evpn": {func(c *site.Config) {
			c.BGP = &site.BGPConfig{ASN: 1, EVPN: &site.EVPNConfig{Reflector: ptr(true)}}
		}, "bgp.evpn.reflector"},
		"transit without evpn": {func(c *site.Config) {
			peer(c, &site.BGPPeerConfig{Name: "p", Address: "10.0.0.9", RemoteASN: 1, Transit: ptr(true)})
		}, "transit"},
		"transit without strict": {func(c *site.Config) {
			c.Transport = &site.TransportConfig{NetBird: &site.NetBirdConfig{Enabled: ptr(true)}}
			c.BGP = &site.BGPConfig{
				ASN:  1,
				EVPN: &site.EVPNConfig{Enabled: ptr(true)},
				Peers: []*site.BGPPeerConfig{
					{Name: "p", Address: "10.0.0.9", RemoteASN: 1, Transit: ptr(true), InPolicy: ptr("allow-all")},
				},
			}
		}, "strict"},
	}

	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			c := parse(t)
			tc.mutate(c)

			err := c.Validate()
			require.Error(t, err)
			assert.Contains(t, err.Error(), tc.want)
			assert.Contains(t, err.Error(), `site "site-a"`)
		})
	}
}

func TestValidateEVPNWithTransit(t *testing.T) {
	c := parse(t)
	c.Transport = &site.TransportConfig{NetBird: &site.NetBirdConfig{Enabled: ptr(true)}}
	c.BGP = &site.BGPConfig{
		ASN:  1,
		EVPN: &site.EVPNConfig{Enabled: ptr(true)},
		Peers: []*site.BGPPeerConfig{
			{Name: "p", Address: "10.0.0.9", RemoteASN: 1, Transit: ptr(true), InPolicy: ptr("strict")},
		},
	}

	require.NoError(t, c.Validate())
}

func TestValidateStaticWAN(t *testing.T) {
	c := parse(t)
	c.Network.WAN.V4 = &site.WANIPConfig{
		Method:   "static",
		IPConfig: site.IPConfig{Address: ptr("192.0.2.2"), Netmask: ptr(24)},
	}
	c.Network.WAN.V6 = &site.WANIPConfig{Method: "dhcp6"}

	require.NoError(t, c.Validate())
}

func TestValidateBridgeInterface(t *testing.T) {
	cases := map[string]struct {
		iface   string
		bridge  *bool
		wantErr bool
	}{
		"bridge at the limit":    {"012345678", ptr(true), false},
		"bridge over the limit":  {"0123456789", ptr(true), true},
		"no bridge long name":    {"0123456789abcdef", nil, false},
		"bridge false long name": {"0123456789abcdef", ptr(false), false},
	}

	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			c := parse(t)
			c.Network.LAN.Interface = tc.iface
			c.Network.LAN.Bridge = tc.bridge

			err := c.Validate()
			if !tc.wantErr {
				require.NoError(t, err)
				return
			}
			require.Error(t, err)
			assert.Contains(t, err.Error(), "network.lan.interface")
			assert.Contains(t, err.Error(), "at most 9 characters")
		})
	}
}

func TestValidateHairpin(t *testing.T) {
	static := func() *site.WANIPConfig {
		return &site.WANIPConfig{
			Method:   "static",
			IPConfig: site.IPConfig{Address: ptr("192.0.2.2"), Netmask: ptr(24)},
		}
	}
	static6 := func() *site.WANIPConfig {
		return &site.WANIPConfig{
			Method:   "static",
			IPConfig: site.IPConfig{Address: ptr("2001:db8::2"), Netmask: ptr(64)},
		}
	}
	entry := []*site.ForwardEntryConfig{{Proto: "tcp", Ports: []int{80}, To: "10.0.0.2"}}
	cases := map[string]struct {
		hairpin *bool
		v4, v6  []*site.ForwardEntryConfig
		wanV4   *site.WANIPConfig
		wanV6   *site.WANIPConfig
		want    string
	}{
		"v4 forwards static v4": {hairpin: ptr(true), v4: entry, wanV4: static()},
		"v6 forwards static v6": {hairpin: ptr(true), v6: entry, wanV4: static(), wanV6: static6()},
		"no forwards dhcp":      {hairpin: ptr(true)},
		"hairpin off dhcp":      {hairpin: ptr(false), v4: entry},
		"hairpin unset dhcp":    {v4: entry},
		"v4 forwards dhcp v4":   {hairpin: ptr(true), v4: entry, want: "network.wan.v4.address"},
		"v6 forwards no wan v6": {hairpin: ptr(true), v6: entry, wanV4: static(), want: "network.wan.v6.address"},
		"v6 forwards dhcp6 wan v6": {
			hairpin: ptr(true), v6: entry, wanV4: static(),
			wanV6: &site.WANIPConfig{Method: "dhcp6"}, want: "network.wan.v6.address",
		},
	}

	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			c := parse(t)
			if tc.wanV4 != nil {
				c.Network.WAN.V4 = tc.wanV4
			}
			c.Network.WAN.V6 = tc.wanV6
			c.Firewall = &site.FirewallConfig{
				Hairpin:  tc.hairpin,
				Forwards: &site.ForwardConfig{V4: tc.v4, V6: tc.v6},
			}

			err := c.Validate()
			if tc.want == "" {
				require.NoError(t, err)
				return
			}
			require.Error(t, err)
			assert.Contains(t, err.Error(), "firewall.hairpin: needs a static "+tc.want)
		})
	}
}

func TestValidateOnLink(t *testing.T) {
	static := func(gateway *string, onLink bool) *site.WANIPConfig {
		return &site.WANIPConfig{
			Method:   "static",
			IPConfig: site.IPConfig{Address: ptr("192.0.2.2"), Netmask: ptr(32)},
			Gateway:  gateway,
			OnLink:   ptr(onLink),
		}
	}
	cases := map[string]struct {
		v4, v6 *site.WANIPConfig
		want   string
	}{
		"v4 static with gateway": {v4: static(ptr("192.0.2.1"), true)},
		"v6 static with gateway": {v6: static(ptr("fe80::1"), true)},
		"v4 off without gateway": {v4: static(nil, false)},
		"v4 dhcp": {
			v4:   &site.WANIPConfig{Method: "dhcp", OnLink: ptr(true)},
			want: "network.wan.v4.onLink",
		},
		"v4 no gateway":    {v4: static(nil, true), want: "network.wan.v4.onLink"},
		"v4 empty gateway": {v4: static(ptr(""), true), want: "network.wan.v4.onLink"},
		"v6 dhcp6": {
			v6:   &site.WANIPConfig{Method: "dhcp6", OnLink: ptr(true)},
			want: "network.wan.v6.onLink",
		},
		"v6 no gateway": {v6: static(nil, true), want: "network.wan.v6.onLink"},
	}

	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			c := parse(t)
			if tc.v4 != nil {
				c.Network.WAN.V4 = tc.v4
			}
			c.Network.WAN.V6 = tc.v6

			err := c.Validate()
			if tc.want == "" {
				require.NoError(t, err)
				return
			}
			require.Error(t, err)
			assert.Contains(t, err.Error(), tc.want)
		})
	}
}

func TestUses(t *testing.T) {
	assert.False(t, (&site.Config{}).UsesNetbird())
	assert.False(t, (&site.Config{}).UsesUPS())
	assert.False(t, (&site.Config{}).UsesCrowdSecConsole())

	c := &site.Config{
		Transport: &site.TransportConfig{NetBird: &site.NetBirdConfig{}},
		Hardware:  &site.HardwareConfig{UPS: &site.UPSConfig{}},
		Security:  &site.SecurityConfig{CrowdSec: &site.CrowdSecConfig{Console: &site.CrowdSecConsoleConfig{}}},
	}
	assert.False(t, c.UsesNetbird(), "enabled defaults to false")
	assert.False(t, c.UsesUPS(), "enabled defaults to false")
	assert.False(t, c.UsesCrowdSecConsole(), "console defaults to false")

	c.Transport.NetBird.Enabled = ptr(true)
	c.Hardware.UPS.Enabled = ptr(true)
	c.Security.CrowdSec.Console.Enabled = ptr(true)
	assert.True(t, c.UsesNetbird())
	assert.True(t, c.UsesUPS())
	assert.True(t, c.UsesCrowdSecConsole(), "CrowdSec defaults to enabled")

	c.Security.CrowdSec.Enabled = ptr(false)
	assert.False(t, c.UsesCrowdSecConsole(), "console needs CrowdSec")
}
