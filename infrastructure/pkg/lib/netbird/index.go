package netbird

import (
	"fmt"

	nbProvider "github.com/KitStream/netbird-pulumi-provider/sdk/go/netbird"
	"github.com/muhlba91/pulumi-shared-library/pkg/lib/netbird/setupkey"
	"github.com/muhlba91/pulumi-shared-library/pkg/model/rotation"
	"github.com/pulumi/pulumi/sdk/v3/go/pulumi"
	"github.com/rs/zerolog/log"

	"github.com/muhlba91/homelab-router-infrastructure/pkg/lib/config"
	"github.com/muhlba91/homelab-router-infrastructure/pkg/model/config/site"
	netbirdModel "github.com/muhlba91/homelab-router-infrastructure/pkg/model/netbird"
)

// setupKeyRotationDays is the rotation period of the setup keys. A key is only used to enroll a router, so a
// rotation does not affect an enrolled one.
const setupKeyRotationDays = 180

// CreateProvider creates the NetBird provider to manage resources of the NetBird instance via its API.
// ctx: The Pulumi context.
// netbirdConfig: The NetBird connection of the core stack.
func CreateProvider(ctx *pulumi.Context, netbirdConfig *netbirdModel.Config) (*nbProvider.Provider, error) {
	return nbProvider.NewProvider(ctx, "netbird", &nbProvider.ProviderArgs{
		ManagementUrl: pulumi.String(netbirdConfig.Address),
		Token:         pulumi.String(netbirdConfig.PAT), // stored as a secret by the provider
	})
}

// CreateSetupKey creates a reusable, non-ephemeral NetBird setup key for the given site that puts the router into
// the backbone group. The key is a secret output (marked by the provider).
// ctx: The Pulumi context.
// provider: The NetBird provider.
// netbirdConfig: The NetBird connection of the core stack.
// site: The site name for which the setup key is created.
func CreateSetupKey(
	ctx *pulumi.Context,
	provider *nbProvider.Provider,
	netbirdConfig *netbirdModel.Config,
	site string,
) (pulumi.StringOutput, error) {
	name := config.ResourceName(site)

	key, err := setupkey.Create(ctx, name, &setupkey.CreateOptions{
		Type: pulumi.String("reusable"),
		// The rotation is named after the key (rotation-netbird-setup-key-<name>).
		Rotation: &rotation.Options{
			Days: setupKeyRotationDays,
		},
		AutoGroups: pulumi.StringArray{
			pulumi.String(netbirdConfig.BackboneGroup),
		},
		PulumiOptions: []pulumi.ResourceOption{pulumi.Provider(provider)},
	})
	if err != nil {
		return pulumi.StringOutput{}, err
	}

	return key.Key, nil
}

// LookupReflectors returns the reflectors among the sites with their NetBird addresses. A router has no address before
// it is enrolled (its peer is named after the site): such a reflector is left out with a warning until the next run.
// Any other failure is an error, so that an outage of NetBird does not remove the reflectors from the routers.
// ctx: The Pulumi context.
// provider: The NetBird provider.
// sites: The site configurations.
func LookupReflectors(
	ctx *pulumi.Context,
	provider *nbProvider.Provider,
	sites []*site.Config,
) ([]netbirdModel.Reflector, error) {
	var reflectors []netbirdModel.Reflector
	for _, data := range sites {
		if !data.IsReflector() {
			continue
		}

		peers, lErr := nbProvider.GetPeers(
			ctx,
			&nbProvider.GetPeersArgs{Name: pulumi.StringRef(data.Name)},
			pulumi.Provider(provider),
		)
		if lErr != nil {
			log.Err(lErr).Msgf("[netbird][reflector] error listing the peers of site: %s", data.Name)
			return nil, lErr
		}
		if len(peers.Ids) == 0 {
			msg := fmt.Sprintf(
				"site %q: not enrolled in NetBird yet, the other sites do not use it as a reflector: run again afterwards",
				data.Name,
			)
			if wErr := ctx.Log.Warn(msg, nil); wErr != nil {
				return nil, wErr
			}
			continue
		}
		if len(peers.Ids) > 1 {
			dErr := fmt.Errorf(
				"site %q: bgp.evpn.reflector: %d NetBird peers have this name, remove the old ones",
				data.Name, len(peers.Ids),
			)
			log.Err(dErr).Msgf("[netbird][reflector] error finding the peer of site: %s", data.Name)
			return nil, dErr
		}

		peer, pErr := nbProvider.LookupPeer(
			ctx,
			&nbProvider.LookupPeerArgs{Id: pulumi.StringRef(peers.Ids[0])},
			pulumi.Provider(provider),
		)
		if pErr != nil {
			log.Err(pErr).Msgf("[netbird][reflector] error reading the peer of site: %s", data.Name)
			return nil, pErr
		}
		if peer.Ip == "" {
			aErr := fmt.Errorf("site %q: bgp.evpn.reflector: the NetBird peer has no address", data.Name)
			log.Err(aErr).Msgf("[netbird][reflector] error reading the address of site: %s", data.Name)
			return nil, aErr
		}
		reflectors = append(reflectors, netbirdModel.Reflector{Name: data.Name, IP: peer.Ip})
	}

	return reflectors, nil
}
