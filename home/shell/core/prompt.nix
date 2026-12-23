##############################################################################
#
# Prompt
#
# Purpose
# -------
# Two-line "rainbow" Starship prompt: filled capsules with rounded caps.
#
# Line 1: ╭─ identity · directory · git branch · git state · git status
#         ───────────── fill ───────────── exit status · duration · time
# Line 2: ╰─ nix shell · toolchains ❯                memory · disk · battery
#
# Design language
# ---------------
# • Colours come from theme/mokka only (Starship palette "mokka"); the
#   shell-prompt check rejects hex literals here.
# • Capsule colour carries meaning: green = branch, yellow = dirty tree
#   (only shown when dirty), peach = rebase/merge in progress, red = root.
# • Git status is detailed and counted, p10k-style: ⇡ahead ⇣behind
#   !modified +staged ?untracked ✘deleted »renamed ≡stashed =conflicted.
# • Exit status: ✔, or ✘ with the meaning (USAGE, NOTFOUND), signal (INT,
#   KILL) or code. Shape and text, not only colour, mark failure.
# • Nerd Font glyphs are written as codepoints (glyph table below):
#   private-use characters are silently dropped by editors and tooling.
#
# Tests: tests/shell-prompt.sh (check shell-prompt) renders the installed
# starship.toml in scratch git repositories.
#
##############################################################################

{ lib, ... }:

let
  mokka = import ../../../theme/mokka/colors.nix;

  # Nerd Font glyphs by codepoint (MesloLGS Nerd Font Mono in foot).
  glyph = code: builtins.fromJSON "\"\\u${code}\"";
  g = {
    capL = glyph "e0b6";
    capR = glyph "e0b4";
    nixos = glyph "f313";
    user = glyph "f007";
    ssh = glyph "f489";
    folder = glyph "f07c";
    lock = glyph "f023";
    branch = glyph "e0a0";
    commit = glyph "f417";
    tag = glyph "f02b";
    merge = glyph "f126";
    snowflake = glyph "f2dc";
    go = glyph "e627";
    python = glyph "e606";
    node = glyph "e718";
    rust = glyph "e7a8";
    docker = glyph "f308";
    chip = glyph "f2db";
    disk = glyph "f0a0";
    hourglass = glyph "f252";
    clock = glyph "f017";
    bolt = glyph "f0e7";
    batteryFull = glyph "f240";
    batteryHalf = glyph "f242";
    batteryEmpty = glyph "f244";
  };

  # A filled capsule: rounded caps in the capsule colour around `body`.
  # `fg` is the text colour inside it.
  capsule = { color, body, fg ? "crust", bold ? false }:
    "[${g.capL}](fg:${color})[${body}](bg:${color} fg:${fg}${lib.optionalString bold " bold"})[${g.capR}](fg:${color})";
in

{
  programs.starship = {
    enable = true;
    enableZshIntegration = true;

    settings = {
      add_newline = true;
      scan_timeout = 30;

      palette = "mokka";
      palettes.mokka = lib.mapAttrs (_: v: "#${v}") mokka.palette;

      # ── Layout ──────────────────────────────────────────────────────
      format = lib.concatStrings [
        "[╭─](fg:surface2)"
        "$os"
        "$username"
        "$hostname"
        "$directory"
        "$git_branch"
        "$git_commit"
        "$git_state"
        "$git_status"
        "$git_metrics"
        "$fill"
        "$status"
        "$cmd_duration"
        "$time"
        "$line_break"
        "[╰─](fg:surface2)"
        "$nix_shell"
        "$golang"
        "$python"
        "$nodejs"
        "$rust"
        "$docker_context"
        "$character"
      ];

      # Right side of line 2: resources, kept quiet (surface capsules).
      right_format = lib.concatStrings [
        "$memory_usage"
        "\${custom.disk}"
        "$battery"
      ];

      # ═══════════════════════════════════════════════════════════════
      # Line 1 — identity, directory, git
      # ═══════════════════════════════════════════════════════════════

      # One blue capsule across os → user → host; red when root.
      os = {
        disabled = false;
        format = "[${g.capL}](fg:blue)[$symbol](bg:blue fg:crust)";
        symbols.NixOS = "${g.nixos} ";
      };

      username = {
        show_always = true;
        style_user = "bg:blue fg:crust bold";
        style_root = "bg:red fg:crust bold";
        format = "[${g.user} $user]($style)";
      };

      hostname = {
        ssh_only = false;
        ssh_symbol = " ${g.ssh}";
        format = "[@$hostname$ssh_symbol ](bg:blue fg:crust)[${g.capR}](fg:blue) ";
      };

      directory = {
        truncation_length = 3;
        truncate_to_repo = true;
        truncation_symbol = "…/";
        home_symbol = "~";
        read_only = " ${g.lock}";
        format = capsule { color = "mauve"; body = "${g.folder} $path$read_only "; bold = true; } + " ";
        repo_root_format = capsule
          {
            color = "mauve";
            body = "${g.folder} $before_root_path$repo_root$path$read_only ";
            bold = true;
          } + " ";
      };

      git_branch = {
        symbol = "${g.branch} ";
        only_attached = true;
        # ivali flow branch names run to ~60 characters.
        truncation_length = 32;
        truncation_symbol = "…";
        format = capsule { color = "green"; body = "$symbol$branch(:$remote_branch) "; bold = true; } + " ";
      };

      # Detached HEAD: the commit (and tag) instead of a branch.
      git_commit = {
        only_detached = true;
        tag_disabled = false;
        tag_symbol = " ${g.tag} ";
        format = capsule { color = "teal"; body = "${g.commit} $hash$tag "; bold = true; } + " ";
      };

      # Rebase / merge / cherry-pick / bisect in progress.
      git_state = {
        format = "(" + capsule {
          color = "peach";
          body = "${g.merge} $state( $progress_current/$progress_total) ";
          bold = true;
        } + " )";
      };

      # Counted, detailed status; the capsule exists only when dirty or
      # out of sync with the upstream.
      git_status = {
        format = "(" + capsule { color = "yellow"; body = " $all_status$ahead_behind"; bold = true; } + " )";
        conflicted = "=$count ";
        stashed = "≡$count ";
        deleted = "✘$count ";
        renamed = "»$count ";
        modified = "!$count ";
        typechanged = "";
        staged = "+$count ";
        untracked = "?$count ";
        ahead = "⇡$count ";
        behind = "⇣$count ";
        diverged = "⇕ ⇡$ahead_count ⇣$behind_count ";
        up_to_date = "";
      };

      git_metrics = {
        disabled = false;
        only_nonzero_diffs = true;
        added_style = "bold fg:green";
        deleted_style = "bold fg:red";
        format = "([+$added ]($added_style))([-$deleted ]($deleted_style))";
      };

      fill = {
        symbol = "─";
        style = "fg:surface1";
      };

      # ── Right of line 1 ─────────────────────────────────────────
      status = {
        disabled = false;
        success_symbol = "✔";
        symbol = "✘";
        recognize_signal_code = true;
        style = "bold fg:red";
        success_style = "bold fg:green";
        format = " [$symbol( $common_meaning)( $maybe_int)( $signal_name)]($style) ";
        pipestatus = true;
        pipestatus_separator = "|";
      };

      cmd_duration = {
        min_time = 2000;
        show_milliseconds = false;
        format = capsule { color = "peach"; body = "${g.hourglass} $duration"; } + " ";
      };

      time = {
        disabled = false;
        time_format = "%H:%M";
        format = capsule { color = "lavender"; body = "${g.clock} $time"; };
      };

      # ═══════════════════════════════════════════════════════════════
      # Line 2 — environment, toolchains, prompt character
      # ═══════════════════════════════════════════════════════════════

      nix_shell = {
        heuristic = true;
        impure_msg = "impure";
        pure_msg = "pure";
        format = capsule { color = "sapphire"; body = "${g.snowflake} $state( $name)"; } + " ";
      };

      golang = {
        detect_extensions = [ "go" ];
        detect_files = [ "go.mod" "go.sum" ];
        format = capsule { color = "sky"; body = "${g.go} $version"; } + " ";
      };

      python = {
        pyenv_version_name = true;
        detect_extensions = [ "py" ];
        detect_files = [ "requirements.txt" "pyproject.toml" "Pipfile" "poetry.lock" ];
        format = capsule { color = "yellow"; body = "${g.python} $version( \\($virtualenv\\))"; } + " ";
      };

      nodejs = {
        detect_extensions = [ "js" "ts" "jsx" "tsx" "mjs" "cjs" ];
        detect_files = [ "package.json" ".node-version" "tsconfig.json" ];
        format = capsule { color = "green"; body = "${g.node} $version"; } + " ";
      };

      rust = {
        detect_extensions = [ "rs" ];
        detect_files = [ "Cargo.toml" ];
        format = capsule { color = "peach"; body = "${g.rust} $version"; } + " ";
      };

      docker_context = {
        only_with_files = false;
        format = capsule { color = "sapphire"; body = "${g.docker} $context"; } + " ";
      };

      character = {
        success_symbol = "[❯](bold fg:green)";
        error_symbol = "[❯](bold fg:red)";
        vimcmd_symbol = "[❮](bold fg:yellow)";
        format = "$symbol ";
      };

      # ── Right of line 2: resources ──────────────────────────────
      memory_usage = {
        disabled = false;
        threshold = -1;
        format = capsule { color = "surface0"; fg = "subtext1"; body = "${g.chip} $ram_pct"; } + " ";
      };

      custom.disk = {
        command = "df -h / | awk 'NR==2{print $3\"/\"$2}'";
        when = true;
        shell = [ "bash" "--noprofile" "--norc" ];
        format = capsule { color = "surface0"; fg = "subtext1"; body = "${g.disk} $output"; } + " ";
      };

      battery = {
        disabled = false;
        charging_symbol = "${g.bolt} ";
        discharging_symbol = "${g.batteryHalf} ";
        full_symbol = "${g.batteryFull} ";
        empty_symbol = "${g.batteryEmpty} ";
        format = "[$symbol$percentage]($style)";
        display = [
          { threshold = 20; style = "bold fg:red"; }
          { threshold = 50; style = "bold fg:yellow"; }
          { threshold = 100; style = "fg:subtext1"; }
        ];
      };
    };
  };

  # ── Auto-refresh (keeps RAM/time/battery current) ──────────────────
  programs.zsh.initContent = ''
    TMOUT=10
    TRAPALRM() {
        zle reset-prompt 2>/dev/null
    }
  '';
}
