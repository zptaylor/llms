# Insert into hosts/ai-host/configuration.nix, after the systemd.user.services.xestrata
# block (hosts/ai-host/configuration.nix:1194-1223).
#
# Boot-enabled 2026-12-07 after the bench gate passed (guard 13/13,
# 245.6 tok/s aggregate over 4 streams, LiteLLM qwen4 verified). The live unit
# lives in hosts/ai-host/configuration.nix; xestrata's wantedBy was dropped in the
# same change, so the previous generation still restores xestrata on card 1.
#
# Also add "xe-serve.service" to xestrata's unitConfig.Conlicts list, so the
# one-engine-per-card rule is reciprocal (AGENTS.md, docs/concurrency.md).

  systemd.user.services.xe-serve = {
    unitConfig = {
      ConditionUser = "USER";
      Conflicts = [
        "xestrata.service"
        "vllm-qwen38-compact.service"
        "vllm-compact.service"
        "vllm-qwen38-27b-stock-card1.service"
        "vllm-inkling2-mini-card1.service"
      ];
    };
    description = "xe-serve (Qwen4-35B-A3B-XeBit4.9) on card 1, host :8095";
    after = [ "network-online.target" "litellm.service" ];
    wants = [ "network-online.target" "litellm.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      Restart = "no";
      WorkingDirectory = "/home/USER/nixos-config/containers/ai-host/xe-serve";
      # v0.18.0 mlock()s the host-RAM PLE n-gram table (19.37 GiB INT8, or 9.54
      # GiB LM4) after probing mlock() before MADV_HUGEPAGE. A user session
      # caps memlock far below that, and the engine then falls back to a partial mlock
      # with 64 MiB of headroom (issue #6).
      LimitMEMLOCK = "infinity";
      Environment = [
        "HOME=/home/USER"
        "PATH=${config.security.wrapperDir}:${pkgs.podman}/bin:${pkgs.podman-compose}/bin:${pkgs.systemd}/bin:${pkgs.curl}/bin:${pkgs.python3}/bin:${pkgs.gnused}/bin:${pkgs.gnugrep}/bin:${pkgs.util-linux}/bin:${pkgs.coreutils}/bin:${pkgs.bash}/bin"
      ];
      ExecStartPre = [
        "${pkgs.coreutils}/bin/test -f /data/models/qwen4-35b-a3b-xebit4.9/config.json"
        "${pkgs.coreutils}/bin/test -f /home/USER/nixos-config/containers/ai-host/xe-serve/.env"
      ];
      ExecStart = "${pkgs.podman-compose}/bin/podman-compose -f /home/USER/nixos-config/containers/ai-host/xe-serve/docker-compose.yml up -d";
      # XeBit3 loads in about 1-2 minutes. The register waits for :8095, then
      # creates or patches the pinned `qwen4` group.
      ExecStartPost = "${pkgs.bash}/bin/bash /home/USER/nixos-config/containers/ai-host/xe-serve/switch-lane.sh register up";
      ExecStop = "${pkgs.podman-compose}/bin/podman-compose -f /home/USER/nixos-config/containers/ai-host/xe-serve/docker-compose.yml down";
      TimeoutStartSec = 1200;
    };
    wantedBy = [ ];
  };
