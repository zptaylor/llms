# qwen4-w8: Qwen4-35B-A3B W8A16 (Xenithium B-Line @ 0e8b35d) on card 1, host :8095.
#
# Boot default since 2026-12-12: the lane replaced xe-serve on card 1.
# The image is localhost/qwen4-w8:0e8b35d, built from the vendored Containerfile.
# The w8 checkpoint is in /data/models/qwen4-35b-a3b-w8/ (see the lane README).
# The launch probe passed (XEN_CONTEXT=524288, int8-v4).
# xe-serve stays on disk but is no longer the boot default.
#
# One ENGINE PER CARD: reciprocal Conflicts= with every other card-1 lane.

  systemd.user.services.qwen4-w8 = {
    unitConfig = {
      ConditionUser = "USER";
      Conflicts = [
        "xestrata.service"
        "vllm-qwen38-compact.service"
        "vllm-compact.service"
        "vllm-qwen38-27b-stock-card1.service"
        "vllm-inkling2-mini-card1.service"
        "xe-serve.service"
      ];
    };
    description = "qwen4-w8 (Qwen4-35B-A3B-W8A16) on card 1, host :8095";
    after = [ "network-online.target" "litellm.service" ];
    wants = [ "network-online.target" "litellm.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      # NO AUTO-RESTART: same rule as every engine here (guard:
      # scripts/test-support/test-vllm-no-autorestart.py).
      Restart = "no";
      WorkingDirectory = "/home/USER/nixos-config/containers/ai-host/qwen4-w8";
      # The engine mlocks the host-RAM PLE n-gram table (21.1 GiB INT8 for the
      # w8 preset; 30.1 GiB of experts read from host RAM at load). A user
      # session caps memlock far below that, and the engine then falls back
      # to a partial mlock and dies.
      LimitMEMLOCK = "infinity";
      Environment = [
        "HOME=/home/USER"
        "PATH=${config.security.wrapperDir}:${pkgs.podman}/bin:${pkgs.podman-compose}/bin:${pkgs.systemd}/bin:${pkgs.curl}/bin:${pkgs.python3}/bin:${pkgs.gnused}/bin:${pkgs.gnugrep}/bin:${pkgs.util-linux}/bin:${pkgs.coreutils}/bin:${pkgs.bash}/bin"
      ];
      ExecStartPre = [
        "${pkgs.coreutils}/bin/test -f /data/models/qwen4-35b-a3b-w8/config.json"
        "${pkgs.coreutils}/bin/test -f /data/models/qwen4-35b-a3b-dflash2/config.json"
        "${pkgs.coreutils}/bin/test -f /home/USER/nixos-config/containers/ai-host/qwen4-w8/server.env"
      ];
      ExecStart = "${pkgs.podman-compose}/bin/podman-compose -f /home/USER/nixos-config/containers/ai-host/qwen4-w8/docker-compose.yml up -d";
      # Engine load is minutes. The register waits for :8095, then upserts the
      # pinned `qwen4` group.
      ExecStartPost = "${pkgs.bash}/bin/bash /home/USER/nixos-config/containers/ai-host/qwen4-w8/switch-lane.sh register up";
      ExecStop = "${pkgs.podman-compose}/bin/podman-compose -f /home/USER/nixos-config/containers/ai-host/qwen4-w8/docker-compose.yml down";
      TimeoutStartSec = 1200;
    };
    # Boot default since 2026-12-12: qwen4-w8 replaced xe-serve on card 1.
    wantedBy = [ "default.target" ];
  };
