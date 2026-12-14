{ inputs, ... }@flakeContext:
{ config, lib, pkgs, ... }:

# LAN syslog bridge: receives syslog on UDP/TCP 514 from devices that can't
# reach the tailnet collector themselves (OPNsense, the Pi pihole, the
# installer ISO), files it under /var/log/remote/<host>/<program>.log for the
# local Wazuh agent, and relays it to the fleet collector on nas01
# (syslog.warthog-royal.ts.net:5515). Also runs goflow2 for OPNsense NetFlow
# (UDP 2055). Lived in hosts/log01 until 2026-12; that box is now vm02 and
# kept the job (same LAN IP, 192.168.10.22, so OPNsense needed no change).
# The Wazuh agent's fleet "default" group reads /var/log/remote/*/*.log, and
# the netflow group reads OPNsense.internal/netflow.log; vm02's agent must
# be in the netflow group.

let
  cfg = config.services.syslogBridge;
in
{
  options.services.syslogBridge.enable =
    lib.mkEnableOption "the LAN syslog receiver/relay and goflow2 NetFlow collector";

  config = lib.mkIf cfg.enable {
    networking.firewall = {
      allowedTCPPorts = [ 514 ];
      allowedUDPPorts = [ 514 ];
    };

    # rsyslog: receive syslog from network devices on UDP/TCP 514
    # Logs stored locally at /var/log/remote/<hostname>/<program>.log
    # (unchanged path/behavior) AND relayed on to nas01's quota'd
    # pool/rsyslog dataset (see hosts/nas01/default.nix), which runs its
    # own receiver and is the long-term copy. Local storage here is now
    # just a short-retention resilience buffer (see logrotate below) in
    # case nas01 is briefly unreachable — nas01's root disk filling to
    # 100% on 2026-10-25 is exactly why this isn't the only copy anymore,
    # and why local retention is kept short with a maxsize backstop.
    # NOTE: do not add a forward action that all messages pass through unless it
    # has its own bounded queue with discard — a dead target (like the retired
    # Splunk host) backpressures the main queue, stalls imtcp reads, and wedges
    # every sender's forward queue fleet-wide (Jun-Jul 2026 outage). The
    # relay-to-nas01 action below reuses common.nix's already-proven
    # disk-assisted queue pattern for exactly this reason.
    services.rsyslogd = {
      enable = true;
      extraConfig = ''
        # Remote inputs are bound to their own ruleset, so network traffic
        # never enters the default ruleset at all. NixOS emits
        # services.rsyslogd.defaultConfig (the *.* -> /var/log/messages and
        # warn rules) and common.nix's forward-everything action BEFORE this
        # extraConfig, so the old "filter remote, then ~ discard" here was too
        # late. Every OPNsense/pihole message was also written to
        # /var/log/messages (5.4G by 2026-11-16) and forwarded twice to the
        # collector: once by common.nix's action, once by the relay below.
        # Both actions also shared queue.filename="collectorfwd", which
        # corrupted the disk queue repeatedly (rsyslog quarantined it as
        # collectorfwd.bad.* on Nov 1/2/5/9 and dropped 798615 messages on
        # Nov 15). The relay now has its own queue file.
        module(load="imudp")
        module(load="imtcp")

        input(type="imudp" port="514" ruleset="remote")
        input(type="imtcp" port="514" ruleset="remote")

        # Per-host log file path template. secpath-replace: HOSTNAME and
        # PROGRAMNAME come from the sender, so neutralise "/" and ".." to
        # keep a crafted message from writing outside /var/log/remote.
        template(name="RemoteHost" type="string"
          string="/var/log/remote/%HOSTNAME:::secpath-replace%/%PROGRAMNAME:::secpath-replace%.log")

        # Per-host log message format: RFC 3164 (traditional syslog) timestamp so
        # Wazuh's syslog pre-decoder extracts hostname and program_name correctly.
        # RFC 3339 (ISO) timestamps cause Wazuh to skip hostname extraction, breaking
        # predecoder.hostname and making it impossible to filter by source host in OSD.
        # Pi-hole sends Tag="pihole-dns:" (colon included) so %syslogtag% already
        # satisfies Wazuh's requirement for a colon after the program name.
        template(name="WazuhSyslog" type="string"
          string="%TIMESTAMP:::date-rfc3164% %HOSTNAME% %syslogtag%%msg%\n")

        ruleset(name="remote") {
          # Anything local that happens to send to 127.0.0.1:514 keeps its
          # old treatment (default ruleset: messages/warn + common.nix's
          # forward) instead of being filed as a remote host.
          if $fromhost-ip == "127.0.0.1" then {
            call RSYSLOG_DefaultRuleset
            stop
          }

          action(type="omfile" dynaFile="RemoteHost" template="WazuhSyslog"
            fileOwner="root" fileGroup="adm" fileCreateMode="0640"
            dirOwner="root" dirGroup="adm" dirCreateMode="0750")

          # Relay the same messages on to the universal collector
          # (syslog-tailscale repo, currently running on nas01 — see its
          # README) — except nas01's own traffic. Every NixOS host
          # (including nas01) now forwards its own syslog directly there
          # via common.nix's logging.forwardSyslog; relaying nas01's own
          # traffic back to it here would round-trip and double-ingest in
          # Wazuh. This host stays as a transitional bridge for devices
          # that can't be repointed yet (OPNsense, pihole). Same
          # disk-assisted queue pattern as common.nix's forward action, but
          # its OWN queue file (see above). Bounded, and it retries instead
          # of blocking, so a slow/unreachable collector can't
          # backpressure imtcp/imudp reads and wedge every sender
          # fleet-wide (the Jun-Jul 2026 failure mode noted above).
          if $fromhost-ip != "100.73.114.76" then {
            action(type="omfwd"
              target="syslog.warthog-royal.ts.net"
              port="5515"
              protocol="tcp"
              queue.type="LinkedList"
              queue.filename="relayfwd"
              queue.diskQueueType="disk"  # classic engine; see modules/common.nix
              queue.maxdiskspace="500m"
              queue.saveonshutdown="on"
              action.resumeRetryCount="-1"
              action.resumeInterval="30")
          }
        }
      '';
    };

    # goflow2 Netflow collector — standalone from the Wazuh stack, writes
    # NDJSON flow records into the same directory rsyslog uses for OPNsense's
    # other forwarded logs (see goflow2-netflow repo + wazuh-tailscale's
    # shared/default/agent.conf for how Wazuh picks it up).
    systemd.services.goflow2-docker = {
      description = "goflow2 Netflow Collector";
      wantedBy = [ "multi-user.target" ];
      after = [ "docker.service" "network-online.target" ];
      wants = [ "network-online.target" ];
      requires = [ "docker.service" ];

      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        WorkingDirectory = "/home/scott/git/goflow2-netflow";
        ExecStart = "${pkgs.docker}/bin/docker compose up -d";
        ExecStop = "${pkgs.docker}/bin/docker compose down";
      };
    };

    # /var/log/remote and its OPNsense.internal subdir exist up front, so
    # goflow2-docker has somewhere to bind-mount even before rsyslog has
    # ever received anything from OPNsense.
    systemd.tmpfiles.rules = [
      "d /var/log/remote 0750 root adm -"
      "d /var/log/remote/OPNsense.internal 0750 root adm -"
    ];

    # Logrotate — 1 month retention for remote syslog collection
    services.logrotate.settings.remote-logs = {
      files = "/var/log/remote/*/*.log";
      frequency = "daily";
      # 7 days, not 30 — nas01's pool/rsyslog dataset (quota=1.5T) is the
      # long-term copy now; this is just a short resilience buffer for
      # when nas01 is briefly unreachable. maxsize: rotate immediately on
      # a volume burst too, not just the daily schedule — unbounded
      # growth between scheduled rotations is exactly how log01's root
      # disk hit 100% on 2026-10-25 in the first place.
      rotate = 7;
      maxsize = "500M";
      compress = true;
      dateext = true;
      missingok = true;
      notifempty = true;
      sharedscripts = true;
      # copytruncate: goflow2 (OPNsense.internal/netflow.log) never reopens
      # its output, so rename-rotation left it writing to a deleted file
      # and Wazuh lost netflow every night. Safe for both writers — goflow2
      # and rsyslog open with O_APPEND, so writes land at the new EOF.
      copytruncate = true;
      postrotate = "systemctl kill -s HUP syslog.service 2>/dev/null || true";
    };

    # Logrotate for the base local syslog outputs — these had no rotation
    # at all, which is how /var/log/messages grew to 22G (OpenSearch
    # repeatedly logging write-failure stack traces as the disk filled,
    # a feedback loop) and took the root filesystem to 100% full on
    # 2026-10-25. The service unit is "syslog.service" on NixOS, not
    # "rsyslog.service" — the postrotate hook above had been silently
    # no-op'ing on the wrong unit name this whole time too.
    services.logrotate.settings.local-syslog = {
      # Must be a list: a single space-separated string is emitted as ONE
      # quoted path ("/var/log/messages /var/log/warn"), which matches no
      # file, and missingok hid that — neither log rotated from 2026-10-25
      # until this was fixed on 2026-11-16 (messages had reached 5.4G).
      files = [ "/var/log/messages" "/var/log/warn" ];
      frequency = "daily";
      rotate = 14;
      maxsize = "500M";
      compress = true;
      dateext = true;
      missingok = true;
      notifempty = true;
      sharedscripts = true;
      postrotate = "systemctl kill -s HUP syslog.service 2>/dev/null || true";
    };
  };
}
