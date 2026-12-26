package site

import "github.com/muhlba91/pulumi-shared-library/pkg/util/defaults"

// Defaults of the optional switches: the defaults of the Nix options, which an unset value leaves in place.
const (
	// defaultEnabled is the default of Config.Enabled: a site is enabled explicitly.
	defaultEnabled = false
	// defaultNetbirdEnabled is the default of NetBirdConfig.Enabled (transport.netbird.enable).
	defaultNetbirdEnabled = false
	// defaultUPSEnabled is the default of UPSConfig.Enabled (hardware.ups.enable).
	defaultUPSEnabled = false
	// defaultCrowdSecEnabled is the default of CrowdSecConfig.Enabled (security.crowdsec.enable).
	defaultCrowdSecEnabled = true
	// defaultCrowdSecConsoleEnabled is the default of CrowdSecConsoleConfig.Enabled
	// (security.crowdsec.console.enable).
	defaultCrowdSecConsoleEnabled = false
)

// Config defines Site-related configuration.
type Config struct {
	// Name is the name of the site: a hostname label, also the name of its file ([<order>-]<name>.yml).
	Name string `yaml:"name"`
	// DeployOrder is the number a file name starts with (<order>-<name>.yml): the sites are deployed in ascending
	// order (sites without one last). Set from the file name, not part of the file.
	DeployOrder *int `yaml:"-"`
	// Enabled indicates whether the site may be deployed; unset means false, so a file that is still being written
	// is never deployed. A disabled site is still rendered and checked, but gets no generated keys
	// or secrets. Disabling a deployed site deletes them: after re-enabling it, the router still has the old deploy
	// key and host key, so the first deploy needs a static key and the new host key pushed by hand (or a reinstall).
	Enabled *bool `yaml:"enabled,omitempty"`
	// Deploy is the deployment configuration (automated deploys by CI) of the site.
	Deploy *DeployConfig `yaml:"deploy,omitempty"`
	// Hardware is the hardware configuration of the site (required).
	Hardware *HardwareConfig `yaml:"hardware"`
	// System is the system configuration (watchdog, garbage collection) of the site.
	System *SystemConfig `yaml:"system,omitempty"`
	// Network is the network configuration of the site (required).
	Network *NetworkConfig `yaml:"network"`
	// DHCP is the DHCP configuration of the site (required).
	DHCP *DHCPConfig `yaml:"dhcp"`
	// DNS is the DNS configuration of the site.
	DNS *DNSConfig `yaml:"dns,omitempty"`
	// Firewall is the firewall configuration of the site.
	Firewall *FirewallConfig `yaml:"firewall,omitempty"`
	// Security is the security configuration (CrowdSec) of the site.
	Security *SecurityConfig `yaml:"security,omitempty"`
	// Observability is the observability configuration (monitoring, logging) of the site.
	Observability *ObservabilityConfig `yaml:"observability,omitempty"`
	// Transport is the transport configuration of the site.
	Transport *TransportConfig `yaml:"transport,omitempty"`
	// Hypervisor is the libvirt/QEMU hypervisor module on the router.
	Hypervisor *HypervisorConfig `yaml:"hypervisor,omitempty"`
	// BGP is the BGP configuration of the site; unset: no BGP section is rendered.
	BGP *BGPConfig `yaml:"bgp"`
}

// IsEnabled reports whether the site is enabled (deployable); unset means disabled.
func (c *Config) IsEnabled() bool {
	return defaults.GetOrDefault(c.Enabled, defaultEnabled)
}

// UsesNetbird reports whether the site runs the NetBird underlay (transport.netbird.enabled).
func (c *Config) UsesNetbird() bool {
	return c.Transport != nil && c.Transport.NetBird != nil &&
		defaults.GetOrDefault(c.Transport.NetBird.Enabled, defaultNetbirdEnabled)
}

// UsesEVPN reports whether the site runs EVPN (bgp.evpn.enabled).
func (c *Config) UsesEVPN() bool {
	return c.BGP != nil && c.BGP.EVPN != nil && defaults.GetOrDefault(c.BGP.EVPN.Enabled, false)
}

// IsReflector reports whether the router reflects the routes between the sites (bgp.evpn.reflector); a disabled site
// does not.
func (c *Config) IsReflector() bool {
	return c.IsEnabled() && c.UsesEVPN() && defaults.GetOrDefault(c.BGP.EVPN.Reflector, false)
}

// UsesCrowdSecConsole reports whether the router runs CrowdSec and enrolls it in the console
// (security.crowdsec.enabled and security.crowdsec.console.enabled).
func (c *Config) UsesCrowdSecConsole() bool {
	if c.Security == nil || c.Security.CrowdSec == nil || c.Security.CrowdSec.Console == nil {
		return false
	}
	crowdSec := c.Security.CrowdSec

	return defaults.GetOrDefault(crowdSec.Enabled, defaultCrowdSecEnabled) &&
		defaults.GetOrDefault(crowdSec.Console.Enabled, defaultCrowdSecConsoleEnabled)
}

// UsesUPS reports whether the router has a UPS (hardware.ups.enabled).
func (c *Config) UsesUPS() bool {
	return c.Hardware != nil && c.Hardware.UPS != nil &&
		defaults.GetOrDefault(c.Hardware.UPS.Enabled, defaultUPSEnabled)
}
