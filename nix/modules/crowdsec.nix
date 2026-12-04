# CrowdSec (router.security.crowdsec): bans sources of attacks seen in sshd's log and the
# firewall's drop log, plus the community blocklist. The bouncer applies the bans in its own
# nftables tables (`crowdsec`, `crowdsec6`, before our filter), which our reloads leave alone.
# State and API credentials (created on the first start) live in /var/lib/crowdsec.
{
  config,
  lib,
  ...
}:
let
  cfg = config.router;
  cs = cfg.security.crowdsec;
  state = "/var/lib/crowdsec/state";
  inherit (config.services.crowdsec) user group;
  # Never banned by a detection: our networks (a manual decision still applies).
  ownNets =
    cfg.trusted.v4
    ++ cfg.trusted.v6
    ++ [
      cfg.lan.v4Net
      cfg.lan.v6Net
    ]
    ++ map (p: p.prefix) cfg.publicV6;
  remediation = scope: {
    name = "default_${lib.toLower scope}_remediation";
    filters = [ "Alert.Remediation == true && Alert.GetScope() == '${scope}'" ];
    decisions = [
      {
        type = "ban";
        duration = cs.banDuration;
      }
    ];
    on_success = "break";
  };
  bouncerFamily = table: {
    enabled = true;
    set-only = false; # the bouncer owns its table and chains
    inherit table;
    chain = "crowdsec-chain";
    priority = -10;
  };
in
lib.mkMerge [
  {
    assertions = [
      {
        assertion = !cs.console.enable || cs.enable;
        message = "router.security.crowdsec.console.enable needs router.security.crowdsec.enable";
      }
    ];
  }
  (lib.mkIf cs.enable {
    services.crowdsec = {
      enable = true;
      hub.collections = [
        "crowdsecurity/linux" # sshd, syslog, whitelists of private ranges
        "crowdsecurity/iptables" # kernel firewall log lines (ours: nft-drop-*), port scans
      ];
      settings = {
        # The state of the earlier releases stays in place: hub, database and credentials.
        config = {
          config_paths.data_dir = state;
          api.server.online_client.credentials_path = "${state}/online_api_credentials.yaml";
        };
        acquisitions = [
          {
            source = "journalctl";
            journalctl_filter = [ "_SYSTEMD_UNIT=sshd.service" ];
            labels.type = "syslog";
          }
          {
            source = "journalctl";
            journalctl_filter = [ "_TRANSPORT=kernel" ];
            labels.type = "syslog";
          }
        ];
        parsers.s02Enrich = [
          {
            name = "router/own-networks";
            description = "Never ban our own networks";
            whitelist = {
              reason = "own network";
              cidr = ownNets;
            };
          }
        ];
        profiles = [
          (remediation "Ip")
          (remediation "Range")
        ];
      };
    };

    # Workarounds for the NixOS modules:
    # * the online API's credentials file must exist (empty) before the first registration;
    # * the bouncer registration unit keeps the static crowdsec user and its own state directory
    #   (the module's dynamic user would sandbox it further; not tested on a router);
    # * crowdsec.service and crowdsec-setup.service need their directories at start (a deploy
    #   creates them in parallel).
    systemd.tmpfiles.settings."11-crowdsec-capi"."${state}/online_api_credentials.yaml".f = {
      inherit user group;
      mode = "0600";
    };

    systemd.services.crowdsec-firewall-bouncer-register.serviceConfig = {
      DynamicUser = lib.mkForce false;
      StateDirectory = lib.mkForce "crowdsec-firewall-bouncer-register";
    };
    systemd.services.crowdsec-dirs = {
      description = "Create the CrowdSec directories";
      before = [
        "crowdsec.service"
        "crowdsec-setup.service"
      ];
      requiredBy = [
        "crowdsec.service"
        "crowdsec-setup.service"
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${config.systemd.package}/bin/systemd-tmpfiles --create --prefix=/var/lib/crowdsec --prefix=/etc/crowdsec";
      };
    };

    services.crowdsec-firewall-bouncer = {
      enable = true;
      createRulesets = false;
      settings = {
        nftables = {
          ipv4 = bouncerFamily "crowdsec";
          ipv6 = bouncerFamily "crowdsec6";
        };
        nftables_hooks = [
          "input"
          "forward"
        ];
      };
    };
  })

  (lib.mkIf (cs.enable && cs.console.enable) {
    router.secrets.crowdsec-enroll-key = { };

    # Enrolled by the module's crowdsec-setup unit on every run (the key is a systemd credential;
    # a failed run is not retried before the next boot or activation). A first enrollment writes
    # the CLI's default sharing into console.yaml; the module's tmpfiles rule resets it from
    # `settings.console.configuration` (all share_* false) on every boot and when the tmpfiles
    # rules change, so the effective value depends on which ran last. An already enrolled
    # instance keeps the file as it is.
    services.crowdsec.settings.console.enrollKeyFile = config.router.secrets.crowdsec-enroll-key.path;
  })
]
