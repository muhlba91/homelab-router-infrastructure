package netbird_test

import (
	"errors"
	"testing"

	"github.com/pulumi/pulumi/sdk/v3/go/common/resource"
	"github.com/pulumi/pulumi/sdk/v3/go/pulumi"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/muhlba91/homelab-router-infrastructure/pkg/lib/netbird"
	"github.com/muhlba91/homelab-router-infrastructure/pkg/model/config/site"
	netbirdModel "github.com/muhlba91/homelab-router-infrastructure/pkg/model/netbird"
	"github.com/muhlba91/homelab-router-infrastructure/test/mocks"
)

// peerMocks answers the peer lookups from a list of peers.
type peerMocks struct {
	mocks.Mocks

	// ids are the IDs of the peers by name.
	ids map[string][]string
	// ips are the addresses of the peers by ID.
	ips map[string]string
	// err is the error of every lookup.
	err error
}

// Call answers a peer lookup.
// args: The function's token and arguments.
func (m peerMocks) Call(args pulumi.MockCallArgs) (resource.PropertyMap, error) {
	if m.err != nil {
		return nil, m.err
	}

	outputs := args.Args.Copy()
	if args.Token == "netbird:index/getPeers:getPeers" {
		ids := []resource.PropertyValue{}
		for _, id := range m.ids[args.Args["name"].StringValue()] {
			ids = append(ids, resource.NewStringProperty(id))
		}
		outputs["ids"] = resource.NewArrayProperty(ids)
		return outputs, nil
	}
	outputs["ip"] = resource.NewStringProperty(m.ips[args.Args["id"].StringValue()])
	return outputs, nil
}

// reflectorSite returns an enabled site with EVPN.
func reflectorSite(name string, reflector bool) *site.Config {
	enabled := true
	return &site.Config{
		Name:    name,
		Enabled: &enabled,
		BGP:     &site.BGPConfig{EVPN: &site.EVPNConfig{Enabled: &enabled, Reflector: &reflector}},
	}
}

func TestLookupReflectors(t *testing.T) {
	sites := []*site.Config{reflectorSite("a", true), reflectorSite("b", true), reflectorSite("c", false)}
	ips := map[string]string{"1": "10.253.0.11", "2": "10.253.0.12"}

	for name, tc := range map[string]struct {
		mocks   peerMocks
		want    []netbirdModel.Reflector
		wantErr string
	}{
		"enrolled": {
			mocks: peerMocks{ids: map[string][]string{"a": {"1"}, "b": {"2"}, "c": {"3"}}, ips: ips},
			want:  []netbirdModel.Reflector{{Name: "a", IP: "10.253.0.11"}, {Name: "b", IP: "10.253.0.12"}},
		},
		"not enrolled yet": {
			mocks: peerMocks{ids: map[string][]string{"b": {"2"}}, ips: ips},
			want:  []netbirdModel.Reflector{{Name: "b", IP: "10.253.0.12"}},
		},
		"same name twice": {
			mocks:   peerMocks{ids: map[string][]string{"a": {"1", "2"}}, ips: ips},
			wantErr: "2 NetBird peers have this name",
		},
		"no address": {
			mocks:   peerMocks{ids: map[string][]string{"a": {"4"}}, ips: ips},
			wantErr: "has no address",
		},
		"netbird unreachable": {
			mocks:   peerMocks{err: errors.New("connection refused")},
			wantErr: "connection refused",
		},
	} {
		t.Run(name, func(t *testing.T) {
			var got []netbirdModel.Reflector
			err := pulumi.RunErr(func(ctx *pulumi.Context) error {
				provider, err := netbird.CreateProvider(
					ctx,
					&netbirdModel.Config{Address: "https://netbird.example.org"},
				)
				if err != nil {
					return err
				}
				got, err = netbird.LookupReflectors(ctx, provider, sites)
				return err
			}, pulumi.WithMocks("project", "stack", tc.mocks))

			if tc.wantErr != "" {
				require.ErrorContains(t, err, tc.wantErr)
				return
			}
			require.NoError(t, err)
			assert.Equal(t, tc.want, got)
		})
	}
}
