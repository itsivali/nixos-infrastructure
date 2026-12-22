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
#   address (itsivali@gmail.com); any other sender needs a verified domain.
#
# Replaces the Outlook/Office365 OAuth2 relay (oauth2ms), which was never
# configured on prague.
#
##############################################################################

{ config, lib, pkgs, ... }:

let
  cfg = config.fleet.notifications;
in
{
  # The recipient is declared, not secret: notify.sh reads it first.
  environment.etc."ivali/notify-to".text = "${cfg.email}\n";

  # Readable by root (deployment-health) and wheel (the reconciler runs as
  # the operator); msmtp reads it at send time via passwordeval.
  sops.secrets.resend_api_key = lib.mkIf cfg.resend.enable {
    sopsFile = ../../secrets/smtp.yaml;
    owner = "root";
    group = "wheel";
    mode = "0440";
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
