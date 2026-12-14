{ inputs, ... }@flakeContext:
{ config, lib, pkgs, ... }:

# go2rtc camera streaming for USB (UVC) webcams, tailnet-only.
#
# Each entry in services.cameraStreams.usbCameras becomes a go2rtc stream
# named after it, read with go2rtc's native v4l2 source as MJPEG. MJPEG is
# passed through untouched (no transcoding), so even a 2-core Celeron copes
# with several 1080p cameras. Watch at
# https://<host>.<tailnet>.ts.net:8443/ (go2rtc's web UI, via Tailscale
# Serve) or pull http://<host>:1984/api/stream.mjpeg?src=<name> from the
# tailnet. go2rtc can transcode to H.264 for WebRTC/RTSP later by adding an
# ffmpeg source ("ffmpeg:<name>#video=h264#hardware" uses VAAPI on Intel).
#
# Use stable device paths: /dev/v4l/by-id/... (needs a unique serial per
# camera) or /dev/v4l/by-path/... (tied to the USB port). /dev/videoN
# numbering changes between boots.
#
# go2rtc is also the intended entry point for PoE/RTSP cameras later: add
# them to services.go2rtc.settings.streams in the host config.

let
  cfg = config.services.cameraStreams;
in
{
  options.services.cameraStreams = {
    enable = lib.mkEnableOption "go2rtc camera streaming";

    usbCameras = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule {
        options = {
          device = lib.mkOption {
            type = lib.types.str;
            example = "/dev/v4l/by-id/usb-Plantronics_Poly_Studio_P5_XXXX-video-index0";
            description = "Stable V4L2 device path of the camera.";
          };
          resolution = lib.mkOption {
            type = lib.types.str;
            default = "1920x1080";
            description = "Capture size (must be an MJPEG mode the camera offers; check with v4l2-ctl --list-formats-ext).";
          };
        };
      });
      default = { };
      description = "USB cameras to stream, keyed by stream name.";
    };
  };

  config = lib.mkIf cfg.enable {
    services.go2rtc = {
      enable = true;
      settings = {
        # API/web UI on all interfaces; the firewall only opens it on
        # tailscale0 (trusted in tailscale.nix), not the LAN.
        api.listen = ":1984";
        streams = lib.mapAttrs (_: cam:
          "v4l2:device?video=${cam.device}&input_format=mjpeg&video_size=${cam.resolution}"
        ) cfg.usbCameras;
      };
    };

    # /dev/video* is root:video; /dev/dri/renderD128 (VAAPI) is root:render.
    systemd.services.go2rtc.serviceConfig.SupplementaryGroups = [ "video" "render" ];

    environment.systemPackages = [ pkgs.v4l-utils ];

    # HTTPS on the tailnet name, port 8443. Port 443 is left for whatever
    # else the host serves (vm02: the Pi-hole UI).
    systemd.services.tailscale-serve-go2rtc = {
      description = "Configure Tailscale Serve for go2rtc";
      after = [ "tailscaled.service" "tailscaled-autoconnect.service" "go2rtc.service" ];
      wants = [ "tailscaled.service" ];
      wantedBy = [ "multi-user.target" ];
      path = [ pkgs.tailscale ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStartPre = pkgs.writeShellScript "wait-for-tailscale" ''
          until tailscale status >/dev/null 2>&1; do
            sleep 2
          done
        '';
        ExecStart = "${pkgs.tailscale}/bin/tailscale serve --bg --https=8443 http://localhost:1984";
        # Two serve units on one host (vm02: Pi-hole + go2rtc) can race at
        # boot: tailscaled rejects the second concurrent change with "etag
        # mismatch" (2026-12-14). Retry instead of staying failed.
        Restart = "on-failure";
        RestartSec = "5s";
      };
    };
  };
}
