{ config, lib, pkgs, ... }:
let
  cfg = config.commandRestore;

  commandRestore = pkgs.writeShellApplication {
    name = "command-restore";
    # jq reads a resume helper's answer; sha256sum (coreutils) names the
    # approval files.
    runtimeInputs = [ pkgs.jq pkgs.coreutils ];
    text = lib.removePrefix "#!/usr/bin/env bash\n"
      (builtins.readFile ./command-restore/command-restore.bash);
  };
  # The shell startup calls it by this path, never through PATH: root-owned
  # at every step (the system profile, then the store), and each deploy
  # points it at the new build, so a shell started before a deploy runs the
  # current one. `a` at the restore prompt re-runs it under sudo (approve),
  # so sudo shows this same path. systemPackages below puts it there.
  bin = "/run/current-system/sw/bin/command-restore";

  # An approval file: the folder, then one word per line, each line ending in
  # a newline; named by the SHA-256 of that content (command-restore's
  # format, see its header).
  approvalText = a: lib.concatMapStrings (s: s + "\n") ([ a.folder ] ++ a.command);
  approvalEntries = user: approvals: map
    (a: lib.nameValuePair
      "command-restore/approvals/${user}/${builtins.hashString "sha256" (approvalText a)}"
      { text = approvalText a; })
    approvals;
in
{
  options.commandRestore = {
    resumeHelpers = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = { claude = "/etc/profiles/per-user/alice/bin/claude-continue"; };
      description = ''
        Resume helpers, by program name: an absolute path to a root-owned
        program that answers `--restore-args -- ARG...` (command-restore's
        header). Each becomes the symlink /etc/command-restore/helpers.d/NAME.
      '';
    };
    approvals = lib.mkOption {
      type = lib.types.attrsOf (lib.types.listOf (lib.types.submodule {
        options = {
          folder = lib.mkOption {
            type = lib.types.strMatching "/[^\n\t]*";
            description = "The absolute folder the command runs in.";
          };
          command = lib.mkOption {
            type = lib.types.nonEmptyListOf (lib.types.strMatching "[ -~]*");
            description = "The program, then its arguments, one per element (printable ASCII).";
          };
        };
      }));
      default = { };
      description = ''
        Declared approvals, by user: each starts on its own in its folder when
        the tab comes back. Installed beside the runtime ones that
        `sudo command-restore approve` writes.
      '';
    };
    fishInit = lib.mkOption {
      type = lib.types.lines;
      readOnly = true;
      description = "fish init lines: the note hooks, the restore prompt and its e.";
    };
    zshInit = lib.mkOption {
      type = lib.types.lines;
      readOnly = true;
      description = "/etc/zdotdir/.zshrc lines: the note hooks, the restore prompt and its e.";
    };
  };

  config = {
    # A helper's name names a file in helpers.d: one plain word (command-
    # restore's plain_re), not an option, not hidden, no /.
    assertions = [{
      assertion = lib.all (n: builtins.match "[A-Za-z0-9_:,@+%][A-Za-z0-9_./=:,@+%-]*" n != null
        && builtins.match ".*/.*" n == null) (lib.attrNames cfg.resumeHelpers)
        && lib.all (p: lib.hasPrefix "/" p) (lib.attrValues cfg.resumeHelpers);
      message = "commandRestore.resumeHelpers: each name must be a plain program name without /, each value an absolute path.";
    }];

    # `command-restore` on PATH starts the noted command by hand and lists or
    # changes your approvals (root-owned, /var/db/command-restore/approvals/<user>/).
    environment.systemPackages = [ commandRestore ];

    environment.etc =
      lib.mapAttrs'
        (name: path: lib.nameValuePair "command-restore/helpers.d/${name}" { source = path; })
        cfg.resumeHelpers
      // lib.listToAttrs (lib.concatLists (lib.mapAttrsToList approvalEntries cfg.approvals));

    # Note each command while it runs in a Ghostty tab or split, so the next
    # shell there can start it again when a Ghostty quit or a restart cut it
    # off. A command that returns with the terminal still there clears it.
    # Every one-line command whose first word is a program from PATH goes to
    # `note`, which alone decides which lines it can keep (its header): a
    # builtin or a function (cd, a wrapper) would come back as some other
    # program of that name, and a multi-line buffer is never one command.
    commandRestore.fishInit = ''
      if status is-interactive; and set -q GHOSTTY_SURFACE_ID
          function __command_restore_note --on-event fish_preexec
              # collect keeps a multi-line buffer whole, so the match sees it.
              set -l line (string trim -- $argv[1] | string collect)
              if test -n "$line"; and not string match -qr -- '\n' "$line"
                  and test "$(type -t -- (string split -f1 ' ' -- $line) 2>/dev/null)" = file
                  set -g __command_restore_noted
                  ${bin} note "$line"
              end
          end
          function __command_restore_clear --on-event fish_postexec
              if set -q __command_restore_noted
                  set -e __command_restore_noted
                  ${bin} clear
              end
          end
          # 3: the user chose e; the line goes on the command line, unrun.
          ${bin} --restore
          if test $status -eq 3; and set -g __command_restore_line (${bin} line)
              function __command_restore_prefill --on-event fish_prompt
                  functions -e __command_restore_prefill
                  commandline -r -- $__command_restore_line
                  set -e __command_restore_line
              end
          end
      end
    '';
    commandRestore.zshInit = ''
      if [[ -n $GHOSTTY_SURFACE_ID ]]; then
        autoload -Uz add-zsh-hook
        zmodload zsh/parameter
        _command_restore_note() {
          [[ -n ''${1//[[:space:]]/} && $1 != *$'\n'* ]] || return 0
          local -a w=(''${=1})
          (( ''${+aliases[$w[1]]} || ''${+functions[$w[1]]} \
             || ''${+builtins[$w[1]]} || ''${+reswords[$w[1]]} )) && return 0
          typeset -g _command_restore_noted=1
          ${bin} note "$1"
        }
        _command_restore_clear() {
          [[ -n ''${_command_restore_noted-} ]] || return 0
          unset _command_restore_noted
          ${bin} clear
        }
        add-zsh-hook preexec _command_restore_note
        add-zsh-hook precmd _command_restore_clear
        # 3: the user chose e; the line goes on the command line, unrun.
        ${bin} --restore
        if (( $? == 3 )); then
          _command_restore_line=$(${bin} line) && print -rz -- "$_command_restore_line"
          unset _command_restore_line
        fi
      fi
    '';
  };
}
