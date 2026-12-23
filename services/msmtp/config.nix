##############################################################################
#
# MSMTP — Outbound Email Relay (Resend)
#
# Purpose
# -------
# Outbound alert email for notify.sh (GitOps reconciler, deployment health,
# token rotation) through Resend SMTP.
#
# Ownership
# ---------
# programs.msmtp, sops.secrets.resend_api_key,
# environment.etc."ivali/notify-to"
#
# Dependencies
# ------------
# - secrets/smtp.yaml key `resend_api_key` (SOPS). Add it with
#   `sops secrets/smtp.yaml`; fleet.notifications.resend.enable turns on by
#   itself once the key exists. Until then sendmail is not installed and
#   notify.sh skips email.
# - The sender (fleet.notifications.resend.from) must be accepted by the
#   Resend account: onboarding@resend.dev only delivers to the account's own
#   address (itsivali@outlook.com; Resend rejects any other recipient
#   with 550); any other sender needs a verified domain.
#
# Replaces the Outlook/Office365 OAuth2 relay (oauth2ms), which was never
# configured on prague.
#
##############################################################################

{ config, lib, pkgs, ... }:

let
  cfg = config.fleet.notifications;
  smtpSecrets = builtins.readFile ../../secrets/smtp.yaml;
  hasKey = name: lib.hasInfix "${name}:" smtpSecrets;

  # Key ids written by scripts/resend-key-rotate.sh; absent until the first
  # rotation, so only declared once present (sops-nix rejects missing keys).
  rotationIds = builtins.filter hasKey [ "resend_api_key_id" "resend_api_key_previous_id" ];
in
{
  # The recipient is declared, not secret: notify.sh reads it first.
  environment.etc."ivali/notify-to".text = "${cfg.email}\n";

  # Readable by root (deployment-health) and wheel (the reconciler runs as
  # the operator); msmtp reads it at send time via passwordeval.
  sops.secrets = lib.mkIf cfg.resend.enable (lib.genAttrs ([ "resend_api_key" ] ++ rotationIds) (_: {
    sopsFile = ../../secrets/smtp.yaml;
    owner = "root";
    group = "wheel";
    mode = "0440";
  }));

  # Monthly key rotation (scripts/resend-key-rotate.sh). Runs as the operator,
  # like gitlab-token-rotate: it needs the age key to re-encrypt
  # secrets/smtp.yaml and the deploy SSH key to push the GitOps branch. The
  # reconciler's timer deploys the pushed key; no privilege is needed here.
  systemd.services.resend-key-rotate = lib.mkIf cfg.resend.enable {
    description = "Rotate the Resend API key (alert email)";
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    path = with pkgs; [ bash coreutils curl jq git openssh sops inetutils ];
    environment = {
      GITOPS_REPO = config.fleet.gitops.repo;
      GITOPS_BRANCH = config.fleet.gitops.branch;
      SOPS_AGE_KEY_FILE = config.sops.age.keyFile;
      GIT_SSH_COMMAND = "ssh -i /home/ivali/.ssh/id_ed25519 -o UserKnownHostsFile=/home/ivali/.ssh/known_hosts -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes";
    };
    serviceConfig = {
      # Wait for the network after resume from suspend; skip the run
      # if the host stays offline (networking/wait-online.nix, #109).
      ExecCondition = "${config.fleet.network.waitOnline}/bin/wait-online";
      Type = "oneshot";
      User = "ivali";
      ExecStart = "${pkgs.bash}/bin/bash ${../../scripts/resend-key-rotate.sh}";
      StateDirectory = "resend-key-rotate";
      UMask = "0077";
      NoNewPrivileges = true;
      PrivateTmp = true;
    };
  };

  systemd.timers.resend-key-rotate = lib.mkIf cfg.resend.enable {
    description = "Monthly Resend API key rotation";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "monthly";
      RandomizedDelaySec = "6h";
      Persistent = true;
    };
  };

  programs.msmtp = lib.mkIf cfg.resend.enable {
    enable = true;
    setSendmail = true;
    defaults = {
      tls = true;
      tls_trust_file = "/etc/ssl/certs/ca-certificates.crt";
      # Logs to the journal (syslog) so every caller, root or not, can log.
      syslog = "LOG_MAIL";
    };
    accounts.default = {
      host = "smtp.resend.com";
      port = 465; # implicit TLS
      tls_starttls = false;
      auth = true;
      user = "resend";
      passwordeval = "${pkgs.coreutils}/bin/cat ${config.sops.secrets.resend_api_key.path}";
      from = cfg.resend.from;
      # notify.sh writes From: gitops@<host>; Resend only accepts its
      # verified sender, so rewrite the header to match the envelope.
      set_from_header = "on";
    };
  };

  warnings = lib.optional (!cfg.resend.enable) ''
    Alert email is off: add resend_api_key to secrets/smtp.yaml
    (`sops secrets/smtp.yaml`) to send notify.sh alerts through Resend.
  '';
}
