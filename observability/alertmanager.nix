##############################################################################
#
# Alertmanager
#
# Purpose
# -------
# Configure Alertmanager with email notification routing.
#
# Ownership
# ---------
# services.prometheus.alertmanager
#
# Responsibilities
# ----------------
# - Route alerts via email
# - Alert grouping and deduplication
# - Silence and inhibition rules
#
##############################################################################

{ config, lib, pkgs, ... }:

let
  cfg = config.ivali.observability;

  # Alert email shares the Resend relay and key with notify.sh
  # (services/msmtp). systemd hands the root-owned SOPS secret to the
  # alertmanager unit as a credential.
  resend = config.fleet.notifications.resend;
  resendCredential = "/run/credentials/alertmanager.service/resend_api_key";
  alertmanagerPort = 9093;
in
{
  options.ivali.observability.alertmanager = {
    enable = lib.mkEnableOption "Alertmanager with email routing";

    smtpSmarthost = lib.mkOption {
      type = lib.types.str;
      default = "smtp.resend.com:465";
      description = "SMTP server address for sending alerts (Resend, implicit TLS)";
    };

    smtpFrom = lib.mkOption {
      type = lib.types.str;
      # Resend accepts only a sender it has verified for the account (see
      # fleet.notifications.resend.from).
      default = resend.from;
      defaultText = lib.literalExpression "config.fleet.notifications.resend.from";
      description = "Sender email address for alerts";
    };

    smtpAuthUsername = lib.mkOption {
      type = lib.types.str;
      default = "resend";
      description = "SMTP authentication username";
    };

    smtpAuthPasswordFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = if resend.enable then resendCredential else null;
      defaultText = lib.literalExpression "the resend_api_key systemd credential when Resend is enabled";
      description = "File containing the SMTP password (read by Alertmanager at startup)";
    };

    emailTo = lib.mkOption {
      type = lib.types.str;
      default = config.fleet.notifications.email;
      defaultText = lib.literalExpression "config.fleet.notifications.email";
      description = "Recipient email address for alerts";
    };

    groupWait = lib.mkOption {
      type = lib.types.str;
      default = "30s";
      description = "Wait time before sending initial alert";
    };

    groupInterval = lib.mkOption {
      type = lib.types.str;
      default = "5m";
      description = "Interval between alert group notifications";
    };

    repeatInterval = lib.mkOption {
      type = lib.types.str;
      default = "4h";
      description = "Interval for repeating unresolved alerts";
    };
  };

  config = lib.mkIf (cfg.enable && cfg.alertmanager.enable) (
    let
      alertCfg = cfg.alertmanager;
      hasSmtpAuth = alertCfg.smtpAuthPasswordFile != null;
    in
    {
      systemd.services.alertmanager.serviceConfig.LoadCredential =
        lib.mkIf (resend.enable && alertCfg.smtpAuthPasswordFile == resendCredential)
          [ "resend_api_key:${config.sops.secrets.resend_api_key.path}" ];

      services.prometheus.alertmanager = {
        enable = true;
        listenAddress = "127.0.0.1";
        port = alertmanagerPort;

        configuration = {
          global = {
            resolve_timeout = "5m";
            smtp_smarthost = alertCfg.smtpSmarthost;
            smtp_from = alertCfg.smtpFrom;
            smtp_require_tls = true;
          } // lib.optionalAttrs hasSmtpAuth {
            smtp_auth_username = alertCfg.smtpAuthUsername;
            smtp_auth_password_file = alertCfg.smtpAuthPasswordFile;
          };

          route = {
            receiver = "email";
            group_by = [ "alertname" "host" ];
            group_wait = alertCfg.groupWait;
            group_interval = alertCfg.groupInterval;
            repeat_interval = alertCfg.repeatInterval;

            routes = [
              {
                match = {
                  severity = "critical";
                };
                receiver = "email-critical";
                group_wait = "10s";
              }
              {
                match = {
                  severity = "warning";
                };
                receiver = "email";
              }
            ];
          };

          receivers = [
            {
              name = "email";
              email_configs = [
                {
                  to = alertCfg.emailTo;
                  send_resolved = true;
                }
              ];
            }
            {
              name = "email-critical";
              email_configs = [
                {
                  to = alertCfg.emailTo;
                  send_resolved = true;
                }
              ];
            }
          ];

          inhibit_rules = [
            {
              source_match = {
                severity = "critical";
              };
              target_match = {
                severity = "warning";
              };
              equal = [ "alertname" "host" ];
            }
          ];
        };
      };

      systemd.services.alertmanager = {
        serviceConfig = {
          # Fix: 16M/12M was too low. At that limit alertmanager sat at ~12M
          # RSS with <100KB free in its cgroup and its HTTP listener stopped
          # accepting connections (curl to 127.0.0.1:9093 → connection
          # refused) even though the unit reported active. Bumped to 160M/128M
          # so it can buffer alert backlog and serve /-/ready + the API.
          MemoryMax = "160M";
          MemoryHigh = "128M";
          CPUQuota = "0.5%";
          CPUWeight = 20;
        };
      };
    }
  );
}
