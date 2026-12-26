package program

import (
	"errors"
	"os"
	"path"
	"path/filepath"

	"github.com/muhlba91/pulumi-shared-library/pkg/util/defaults"
	"github.com/muhlba91/pulumi-shared-library/pkg/util/dir"
	"github.com/muhlba91/pulumi-shared-library/pkg/util/storage"
	scwUpload "github.com/muhlba91/pulumi-shared-library/pkg/util/storage/scaleway"
	"github.com/pulumi/pulumi/sdk/v3/go/pulumi"

	"github.com/muhlba91/homelab-router-infrastructure/pkg/lib/config"
	"github.com/muhlba91/homelab-router-infrastructure/pkg/lib/netbird"
	"github.com/muhlba91/homelab-router-infrastructure/pkg/lib/site"
)

const (
	// outputDir is the local directory the files are written to (the router fleet's OUTPUTS).
	outputDir = "outputs"
	// secretPermissions are the permissions of the written files.
	secretPermissions os.FileMode = 0o600
	// outputDirPermissions are the permissions of the output directories, which hold private keys.
	outputDirPermissions os.FileMode = 0o700
)

// Run is the Pulumi program: it creates the resources of every site and writes its files.
// ctx: The Pulumi context.
func Run(ctx *pulumi.Context) error {
	sites, sshKeys, netbirdConfig, crowdsecConfig, err := config.LoadConfig(ctx)
	if err != nil {
		return err
	}

	if dErr := dir.Create(outputDir); dErr != nil {
		return dErr
	}

	netbirdProvider, pErr := netbird.CreateProvider(ctx, netbirdConfig)
	if pErr != nil {
		return pErr
	}

	reflectors, rErr := netbird.LookupReflectors(ctx, netbirdProvider, sites)
	if rErr != nil {
		return rErr
	}
	netbirdConfig.Reflectors = reflectors

	outputs := pulumi.Map{}
	for _, data := range sites {
		siteData, sErr := site.ConfigureSite(ctx, data, sshKeys, netbirdConfig, netbirdProvider)
		if sErr != nil {
			return sErr
		}

		var enrollKey pulumi.StringInput
		if data.IsEnabled() && data.UsesCrowdSecConsole() {
			key := pulumi.String(defaults.GetOrDefault(crowdsecConfig.EnrollKey, ""))
			secret, ok := pulumi.ToSecret(key).(pulumi.StringOutput)
			if !ok {
				return errors.New("the CrowdSec enroll key is not a string")
			}
			enrollKey = secret
		}

		if wErr := writeOutputFiles(ctx, data.Name, siteData, enrollKey); wErr != nil {
			return wErr
		}

		outputs[data.Name] = siteOutput(siteData)
	}

	ctx.Export("sites", outputs)

	return nil
}

// siteOutput returns a site's part of the stack output "sites": {passwords: {adguard, nut}}. The nut password is
// only there for a site with a UPS; a disabled site has none.
// siteData: The generated resources and files of the site.
func siteOutput(siteData *site.Data) pulumi.Map {
	passwords := pulumi.Map{}
	if siteData.AdguardPassword != nil {
		passwords["adguard"] = *siteData.AdguardPassword
	}
	if siteData.NutPassword != nil {
		passwords["nut"] = *siteData.NutPassword
	}

	return pulumi.Map{"passwords": passwords}
}

// outputFile is a file of a site below outputs/ and in the bucket.
type outputFile struct {
	// dir is the directory of the file below the output directory and the bucket path.
	dir string
	// name is the file name.
	name string
	// content is the content of the file.
	content pulumi.StringInput
}

// outputFiles returns the files of a site: sites/<site>/vars.nix and, for what the site has, keys/<site>/deploy-key
// (the deploy user's private key), keys/<site>/adguard-password (for logging in) and keys/<site>/secrets/ (pushed
// to the router: the SSH host key, the AdGuard password hash, the NetBird setup key, the NUT password, the CrowdSec
// console enroll key).
// name: The name of the site.
// siteData: The generated resources and files of the site.
// enrollKey: The CrowdSec console enroll key; nil for a site that does not enroll.
func outputFiles(name string, siteData *site.Data, enrollKey pulumi.StringInput) []outputFile {
	keysDir := site.KeysDir(name)
	secretsDir := path.Join(keysDir, "secrets")

	files := []outputFile{{site.VarsDir(name), "vars.nix", siteData.Vars}}
	if siteData.DeployKey != nil {
		files = append(files, outputFile{keysDir, "deploy-key", siteData.DeployKey.PrivateKeyOpenssh})
	}
	if siteData.HostKey != nil {
		files = append(files, outputFile{secretsDir, "ssh-host-key", siteData.HostKey.PrivateKeyOpenssh})
	}
	if siteData.NetbirdSetupKey != nil {
		files = append(files, outputFile{secretsDir, "netbird-setup-key", *siteData.NetbirdSetupKey})
	}
	if siteData.NutPassword != nil {
		files = append(files, outputFile{secretsDir, "nut-password", *siteData.NutPassword})
	}
	if siteData.AdguardPassword != nil {
		files = append(files, outputFile{keysDir, "adguard-password", *siteData.AdguardPassword})
	}
	if siteData.AdguardPasswordHash != nil {
		files = append(files, outputFile{secretsDir, "adguard-password-hash", *siteData.AdguardPasswordHash})
	}
	if enrollKey != nil {
		files = append(files, outputFile{secretsDir, "crowdsec-enroll-key", enrollKey})
	}

	return files
}

// writeOutputFiles writes the files of a site below outputs/ (the layout the router fleet's ./router reads) and
// uploads them to the bucket under the same paths.
// ctx: The Pulumi context.
// name: The name of the site.
// siteData: The generated resources and files of the site.
// enrollKey: The CrowdSec console enroll key; nil for a site that does not enroll.
func writeOutputFiles(ctx *pulumi.Context, name string, siteData *site.Data, enrollKey pulumi.StringInput) error {
	for _, file := range outputFiles(name, siteData, enrollKey) {
		// The files are written asynchronously, and a failed write is only logged: create the directory first.
		outputPath := filepath.Join(".", outputDir, filepath.FromSlash(file.dir))
		if err := os.MkdirAll(outputPath, outputDirPermissions); err != nil {
			return err
		}

		scwUpload.WriteFileAndUpload(ctx, &storage.WriteFileAndUploadOptions{
			BucketID:    config.BucketID,
			BucketPath:  path.Join(config.BucketPath, file.dir),
			OutputPath:  outputPath,
			Name:        file.name,
			Content:     file.content,
			Labels:      config.CommonLabels(),
			Permissions: []os.FileMode{secretPermissions},
		})
	}

	return nil
}
