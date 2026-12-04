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
  enrolled = "${state}/console-enrolled";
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
    # * the registration keeps the static crowdsec user and its own state directory (the
    #   module's dynamic user would sandbox it further; not tested on a router);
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
    router.secrets.crowdsec-enroll-key = {
      owner = user;
      inherit group;
    };

    # Once: the marker keeps it from asking the console again on every boot. All sharing
    # options stay off (`--disable all`); the router then waits for acceptance in the console.
    systemd.services.crowdsec-console-enroll = {
      description = "Enroll CrowdSec in the console";
      after = [
        "crowdsec.service"
        "network-online.target"
      ];
      wants = [
        "crowdsec.service"
        "network-online.target"
      ];
      wantedBy = [ "multi-user.target" ];
      unitConfig = {
        ConditionPathExists = "!${enrolled}";
        StartLimitIntervalSec = 0;
      };
      serviceConfig = {
        Type = "oneshot";
        User = user;
        Group = group;
        Restart = "on-failure";
        RestartSec = "5min";
      };
      script = ''
        ${lib.getExe' config.services.crowdsec.package "cscli"} -c /etc/crowdsec/config.yaml \
          console enroll --disable all --name ${config.networking.hostName} \
          "$(cat ${config.router.secrets.crowdsec-enroll-key.path})"
        touch ${enrolled}
      '';
    };
  })
]
