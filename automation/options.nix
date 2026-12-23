##############################################################################
#
# Automation Options
#
# Purpose
# -------
# Declares all configuration options consumed by the automation modules,
# including GitOps, reconciler, and notification settings.
#
# Ownership
# ---------
# Willis Ivali <ivali>
#
# Responsibilities
# ----------------
# - Declare fleet.gitops options (repo URL, branch)
# - Declare fleet.gitopsReconciler options (retries, doctor, canary)
# - Declare fleet.notifications options (email, OAuth2)
#
##############################################################################

{ lib
, ...
}:

with lib;

{
  options.fleet = {

    ############################################################
    # GitOps Configuration
    ############################################################

    gitops = {

      repo = mkOption {
        type = types.str;
        default = "";
        example = "git@gitlab.com:willisivali/nixos-infrastructure.git";
        description = ''
          Git repository used for GitOps reconciliation.
        '';
      };

      branch = mkOption {
        type = types.str;
        default = "main";
        example = "main";
        description = ''
          Git branch monitored by the GitOps reconciler.
        '';
      };

    };

    ############################################################
    # GitOps Reconciler Configuration
    ############################################################

    gitopsReconciler = {

      maxRetries = mkOption {
        type = types.int;
        default = 3;
        description = "Max retries for transient operations (git fetch, git pull)";
      };

      retryDelay = mkOption {
        type = types.str;
        default = "5";
        description = "Initial retry backoff delay in seconds";
      };

      useIvaliDoctor = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Use ivali doctor for post-deployment health checks.
          Falls back to deployment-health.sh when unavailable.
        '';
      };

      canary = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Run a NixOS VM smoke test (canary) before activating a new
          generation. Adds a full VM build + boot to every deploy; set to
          false to deploy directly after flake check + build.
        '';
      };

      gracePeriod = mkOption {
        type = types.int;
        default = 30;
        description = ''
          Seconds to wait after nixos-rebuild switch for services to settle
          before running the post-deployment health gate. Increase on slow
          hardware or for services with long startup times.
        '';
      };

    };

    ############################################################
    # Notification Configuration
    ############################################################

    notifications = {

      email = mkOption {
        type = types.str;
        default = "itsivali@outlook.com";
        example = "admin@example.com";
        description = ''
          Recipient of infrastructure alert email. Written to
          /etc/ivali/notify-to, which scripts/notify.sh prefers over the
          notify_email SOPS secret.
        '';
      };

      resend = {
        enable = mkOption {
          type = types.bool;
          # On as soon as the API key exists in secrets/smtp.yaml (SOPS
          # keeps key names in plaintext, so this needs no decryption).
          default = lib.hasInfix "resend_api_key:" (builtins.readFile ../secrets/smtp.yaml);
          defaultText = lib.literalExpression ''"resend_api_key" is a key of secrets/smtp.yaml'';
          description = ''
            Send alert email through Resend SMTP (smtp.resend.com:465) with
            the API key from the resend_api_key SOPS secret.
          '';
        };

        from = mkOption {
          type = types.str;
          default = "onboarding@resend.dev";
          description = ''
            Sender address. Resend rejects any From that is not on a domain
            verified for the account; onboarding@resend.dev needs no domain
            but only delivers to the address the Resend account is
            registered with.
          '';
        };
      };

    };

  };
}
