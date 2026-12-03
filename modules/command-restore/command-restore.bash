#!/usr/bin/env bash
# command-restore: start a command again in the Ghostty tab or split where a
# Ghostty quit or a restart cut it off.
#
# Usage:
#   command-restore                    start the command noted for this tab or split
#   command-restore --restore          at shell start: start an approved command,
#                                      ask about any other
#   command-restore line               print the noted line and forget it, for
#                                      the shell to put on its command line (e)
#   command-restore note <line>        note the command line that starts now (shell hook)
#   command-restore clear              forget it: the command returned (shell hook)
#   command-restore list               list your approved commands, both folders
#   sudo command-restore approve <folder> <command> [<arg>...]
#                                      approve a command in a folder to start on its own
#   sudo command-restore revoke <folder> <command> [<arg>...]
#                                      take an approval back
#
# The root-owned shell startup (fish init, /etc/zdotdir/.zshrc) calls `note`
# with every one-line command whose first word is a program on PATH, and
# `clear` once it returns. `clear` keeps the note when the terminal is gone
# (see have_terminal), so a note survives only when a Ghostty quit or a
# restart cut the command off.
#
# Which lines are noted. The line is split here, never by a shell, and only
# into words that fish and zsh both read the same way, with nothing expanded:
#   a plain word    letters, digits, - _ . / = : , @ + %, not starting with =
#                   (zsh turns a word starting with = into a program's path)
#   '...'           holding no ' and no \
#   "..."           holding no ", $, `, \ or ! (interactive zsh expands ! there)
# separated by spaces. A word holding a control character, or a line with any
# other form (a glob, ~, $VAR, a pipe, two quotes in one word), is not noted.
# So the words noted are the words the program got.
#
# Notes, one per surface, keyed by GHOSTTY_SURFACE_ID (Ghostty patch
# surface-id; Ghostty saves the id with the window state):
#   $XDG_STATE_HOME/command-restore/<SURFACE_ID>
# Line 1 is the folder, then one line per word, the program first; every line
# ends with a newline. No word holds a newline, so nothing needs quoting.
# Notes are user-writable, so they are data: every line is checked again when
# read, nothing passes through a shell, and the program is looked up on PATH
# again at start.
#
# A line about to run is shown, approved and put on the command line in the
# same forms: a plain word bare, anything else in single quotes, or in double
# quotes when it holds a single quote. A line with a word outside printable
# ASCII does not start: a direction mark, a zero-width or a look-alike
# character would make the line shown differ from the line that runs.
#
# Approvals are root-owned, because files the user can write would approve
# anything for any process running as the user. Each user has two folders, and
# an approval in either one counts:
#   /var/db/command-restore/approvals/<user>/  written by `sudo command-restore approve`
#   /etc/command-restore/approvals/<user>/     declared: nix-config installs them
#                                              (commandRestore.approvals.<user>)
# One file per approval, in the note's format: the folder, then the words. The
# file is named by the SHA-256 of its content (lowercase hex), so a check opens
# one file and compares its content; the name is a lookup key, not a
# protection. An approval covers the folder and the command together, so a
# note (or a window state that opens a shell elsewhere) cannot pick another
# folder for an approved command. An approved command starts on its own, but
# only when its program resolves to a root-owned path; every other command
# asks, and Enter declines: a command cut off midway may be one that must not
# run twice. At the prompt, e puts the line on the shell's command line
# instead, unrun, to change before Enter: the shell startup calls `line` when
# --restore exits 3 (fish commandline -r, zsh print -z).
#
# Resume helpers. Some programs resume rather than start again: running the
# same line would begin anew, or send something a second time. Such a program
# has a helper, named after it in a root-owned folder:
#   /etc/command-restore/helpers.d/<program>   nix-config: commandRestore.resumeHelpers
# The entry (a symlink, as nix-config places it) must resolve to a root-owned
# executable. At restore it runs, in the noted folder, as
#   <helper> --restore-args -- <noted arguments after the program>
# and answers on stdout with one JSON object:
#   {"keep": [<arguments to keep>], "add": [<arguments to add>]}
# `keep` may only leave noted arguments out, in their order; it can never put
# one into the line. The approval covers the program and `keep`; the line that
# runs adds `add`, drawn dim. Exit 1 means nothing to resume here: its first
# stderr line is shown and the note is dropped. Any other failure keeps the
# note and starts nothing. No folder or no entry: the noted line runs as it is.
#
# Needs bash 4 or later (mapfile), jq (the helper's answer) and sha256sum
# (coreutils; approval file names) on PATH; the Nix package puts them there.
#
# Nothing here changes folder. Ghostty restores each surface's folder (the
# last one its shell reported), and a command starts only when the shell
# starts in the folder it was noted in; elsewhere this says where it ran and
# stops. The shell keeps its folder, so Cmd+T copies the right one and the
# shell is still there when the command returns.

set -uo pipefail

usage() {
  cat <<'EOF'
Usage:
  command-restore                    start the command noted for this tab or split
  command-restore --restore          at shell start: start an approved command,
                                     ask about any other
  command-restore line               print the noted line and forget it, for
                                     the shell to put on its command line (e)
  command-restore note <line>        note the command line that starts now (shell hook)
  command-restore clear              forget it: the command returned (shell hook)
  command-restore list               list your approved commands, both folders
  sudo command-restore approve <folder> <command> [<arg>...]
                                     approve a command in a folder to start on its own
  sudo command-restore revoke <folder> <command> [<arg>...]
                                     take an approval back
EOF
}

uuid_re='^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$'
plain_re='^[A-Za-z0-9_./:,@+%-][A-Za-z0-9_./=:,@+%-]*$'
printable_re='^[ -~]*$'
hash_re='^[0-9a-f]{64}$'
approvals_dir=/var/db/command-restore/approvals
declared_dir=/etc/command-restore/approvals
helpers_dir=/etc/command-restore/helpers.d

# Commands that would restart this one.
skip_names=(command-restore)

surface=${GHOSTTY_SURFACE_ID:-}
dir="${XDG_STATE_HOME:-$HOME/.local/state}/command-restore"
record="$dir/$surface"

fail() {
  printf 'command-restore: %s\n' "$1" >&2
  exit 1
}

need_surface() {
  [[ -n "$surface" ]] || fail "not in a Ghostty tab or split (GHOSTTY_SURFACE_ID is unset)"
  [[ "$surface" =~ $uuid_re ]] || fail "GHOSTTY_SURFACE_ID is not a UUID"
}

# Byte-wise checks (C locale): no control character (tab and newline
# included), and printable ASCII only.
no_cntrl() {
  local LC_ALL=C
  [[ ! "$1" =~ [[:cntrl:]] ]]
}
printable() {
  local LC_ALL=C
  [[ "$1" =~ $printable_re ]]
}

# A program name: a plain word that is not an option.
program_word() {
  [[ "$1" =~ $plain_re && "$1" != -* ]]
}

# Split a command line into tok (see the header for the forms). Fails on
# anything else, so the line is not noted.
tokenize() {
  local s=$1 w n
  local p_re='^ *([A-Za-z0-9_./:,@+%-][A-Za-z0-9_./=:,@+%-]*)( +|$)'
  local sq_re="^ *'([^'\\\\]*)'( +|\$)"
  local dq_re='^ *"([^"$`\\!]*)"( +|$)'
  tok=()
  while [[ -n "${s// /}" ]]; do
    [[ "$s" =~ $p_re || "$s" =~ $sq_re || "$s" =~ $dq_re ]] || return 1
    # Taken before no_cntrl, whose own match resets BASH_REMATCH.
    w=${BASH_REMATCH[1]} n=${#BASH_REMATCH[0]}
    no_cntrl "$w" || return 1
    tok+=("$w")
    s=${s:n}
  done
  (( ${#tok[@]} > 0 ))
}

# One word as the shells read it back unchanged, on stdout. Fails for a word
# no form holds.
quote_word() {
  local w=$1
  if [[ "$w" =~ $plain_re ]]; then
    printf '%s' "$w"
  elif [[ "$w" != *[\'\\]* ]]; then
    printf "'%s'" "$w"
  elif [[ "$w" != *[\"\$\`\\!]* ]]; then
    printf '"%s"' "$w"
  else
    return 1
  fi
}

# Words as one line in those forms, into `shown`. Fails when a word is
# outside printable ASCII or fits no form.
shell_line() {
  local w q
  shown=''
  for w in "$@"; do
    printable "$w" || return 1
    q=$(quote_word "$w") || return 1
    shown+="${shown:+ }$q"
  done
}

# Read a file of lines into `lines`. Fails unless it ends with a newline.
read_lines() {
  local s
  s=$(cat -- "$1" 2>/dev/null && printf x) || return 1
  s=${s%x}
  [[ -n "$s" && "$s" == *$'\n' ]] || return 1
  mapfile -t lines <<<"${s%$'\n'}"
}

# A folder and words as a file's content, into `content`: the note and
# approval format. Fails on a relative folder, a control character, or a
# first word that is no program name.
file_content() {
  local w folder=$1; shift
  [[ "$folder" == /* ]] && no_cntrl "$folder" || return 1
  (( $# > 0 )) && program_word "$1" || return 1
  content="$folder"$'\n'
  for w in "$@"; do
    no_cntrl "$w" || return 1
    content+="$w"$'\n'
  done
}

# Whether this process still has its terminal. Closing a tab or split, or
# quitting Ghostty, hangs up the terminal: Ghostty signals the tab's process
# group (src/termio/Exec.zig killPid), its session leader exits, and the
# kernel takes the terminal away from everything left in the session. Only
# then does a program in the foreground get the hangup, so by the time it
# returns, /dev/tty can no longer be opened. The exit status can't tell the
# two apart: WeeChat answers a hangup with /quit and exits 0 (measured
# 2026-10-07).
have_terminal() {
  { : </dev/tty; } 2>/dev/null
}

# Every component of the path, and of what it resolves to, is root-owned and
# writable by nobody this user can act as: not by others, and not by a group
# the user is in. (/nix/store is group-writable by the Nix build group, which
# the user is not in, and sticky.) So no process running as the user could
# have put the program there.
root_owned_path() {
  local p=$1 real node c owner group mode g
  local -a parts groups
  real=$(/bin/realpath -- "$p" 2>/dev/null) || return 1
  read -r -a groups < <(/usr/bin/id -G)
  for p in "$p" "$real"; do
    node=''
    IFS=/ read -r -a parts <<<"${p#/}"
    for c in "${parts[@]}"; do
      node="$node/$c"
      [[ -L "$node" ]] && continue          # the target is checked via $real
      read -r owner group mode < <(/usr/bin/stat -f '%u %g %Lp' -- "$node" 2>/dev/null) || return 1
      [[ "$owner" == 0 ]] || return 1
      (( (8#$mode & 8#002) == 0 )) || return 1
      if (( (8#$mode & 8#020) != 0 )); then
        for g in "${groups[@]}"; do [[ "$g" == "$group" ]] && return 1; done
      fi
    done
  done
}

# Read the note into cwd and words. Fails on anything that is not a valid note.
read_note() {
  local -a lines
  [[ -f "$record" ]] && read_lines "$record" || return 1
  (( ${#lines[@]} >= 2 )) || return 1
  cwd=${lines[0]}
  words=("${lines[@]:1}")
  file_content "$cwd" "${words[@]}" || return 1
  [[ -d "$cwd" ]]
}

# Point approved_udir and declared_udir at one user's approvals: the account
# running this, or under sudo the account that ran sudo (sudo sets SUDO_USER
# itself, so the caller cannot choose it).
lists_for() {
  [[ "$1" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] || fail "not a user name: $1"
  approved_udir=$approvals_dir/$1
  declared_udir=$declared_dir/$1
}

# The user that ran sudo, for the root-side subcommands.
sudo_user() {
  (( EUID == 0 )) || fail "$1 writes a root-owned folder: run it with sudo"
  [[ -n "${SUDO_USER:-}" && "$SUDO_USER" != root ]] \
    || fail "$1 names the user by sudo: run sudo command-restore $1 from that account"
  lists_for "$SUDO_USER"
}

# The approval for a folder and words: content, its file name (hash) and the
# line as shown (shown). Fails as file_content does, or when the line cannot
# be shown.
approval_for() {
  local out
  file_content "$@" || return 1
  shell_line "${@:2}" || return 1
  out=$(printf '%s' "$content" | sha256sum) || return 1
  hash=${out%% *}
  [[ "$hash" =~ $hash_re ]]
}

# Whether a folder holds this approval: the file named by its hash, with this
# exact content.
has_approval() { # <folder of approvals>
  local f=$1/$hash got
  [[ -f "$f" ]] || return 1
  got=$(cat -- "$f" 2>/dev/null && printf x) || return 1
  [[ "${got%x}" == "$content" ]]
}

is_approved() {
  approval_for "$cwd" "${approve_words[@]}" || return 1
  has_approval "$approved_udir" || has_approval "$declared_udir"
}

# An approval as a person reads it, under the line that says what happened to
# it: the command and the folder are both values whose length this program
# does not choose, so each ends a labeled row of its own, indented under that
# line. The gutter is the widest label (command:) and two spaces. Prints on
# stdout; a caller writing to stderr redirects.
approval_rows() { # <folder> <shown line>
  printf '  %s%-9s%s %s\n' "$C_B" command: "$C_OFF" "$2"
  printf '  %s%-9s%s %s\n' "$C_B" folder: "$C_OFF" "$1"
}

# A folder as prose: ~ for home, control characters removed.
tilde() {
  local f=$1
  [[ "$f" == "$HOME" || "$f" == "$HOME"/* ]] && f="~${f#"$HOME"}"
  LC_ALL=C tr -d '[:cntrl:]' <<<"$f"
}

# Whether the shell is in the noted folder. Physical paths, so a symlinked
# spelling of the same folder matches.
in_noted_folder() {
  local there
  here=$(pwd -P) || return 1
  there=$(cd -P -- "$cwd" 2>/dev/null && pwd -P) || return 1
  [[ "$here" == "$there" ]]
}

# Ask the program's resume helper (header), if it has one: approve_words
# keeps what the helper keeps, add_words gets what it adds. Fails with `why`
# set; keep_note says whether the note stays.
ask_helper() {
  local name=${words[0]##*/} h out errf rc=0 n i k
  local -a lines
  h=$helpers_dir/$name
  [[ "$name" != .* ]] || return 0
  [[ -e "$h" || -L "$h" ]] || return 0
  if ! root_owned_path "$h" || [[ ! -x "$h" ]]; then
    why="its resume helper is not a root-owned program: $h"
    keep_note=1
    return 1
  fi
  errf=$(mktemp "${TMPDIR:-/tmp}/command-restore.XXXXXX") || {
    why="cannot make a temporary file"; keep_note=1; return 1; }
  out=$("$h" --restore-args -- "${words[@]:1}" 2>"$errf") || rc=$?
  if (( rc == 1 )); then
    IFS= read -r why <"$errf" || true
    why=$(LC_ALL=C tr -d '[:cntrl:]' <<<"$why")
    [[ -n "$why" ]] || why="its resume helper found nothing to resume here"
    rm -f -- "$errf"
    return 1
  fi
  rm -f -- "$errf"
  if (( rc != 0 )); then
    why="its resume helper failed (exit $rc): $h"
    keep_note=1
    return 1
  fi
  # One object, two arrays of strings without a control character; printed
  # as the length of keep, then keep, then add, one per line.
  out=$(jq -rs '
    if length == 1 and (.[0] | type == "object" and (keys == ["add", "keep"])
        and (.keep | type == "array") and (.add | type == "array")
        and all(.keep[], .add[]; type == "string"
          and (explode | all(. >= 32 and . != 127))))
    then .[0] | (.keep | length), .keep[], .add[]
    else error("not the helper answer") end' <<<"$out" 2>/dev/null && printf x) || {
    why="its resume helper gave no valid answer: $h"; keep_note=1; return 1; }
  mapfile -t lines <<<"${out%$'\n'x}"
  n=${lines[0]}
  # keep: the noted arguments, some left out, none added, order kept.
  i=1
  approve_words=("${words[0]}")
  for k in "${lines[@]:1:n}"; do
    while (( i < ${#words[@]} )) && [[ "${words[i]}" != "$k" ]]; do i=$((i + 1)); done
    if (( i >= ${#words[@]} )); then
      why="its resume helper put an argument into the noted line: $h"
      keep_note=1
      return 1
    fi
    approve_words+=("$k")
    i=$((i + 1))
  done
  add_words=("${lines[@]:n+1}")
}

# Resolve the program and fill approve_words and run_words. Fails with `why`
# set; keep_note says whether the note stays.
prepare() {
  keep_note=0
  add_words=()
  path=$(type -P -- "${words[0]}") || { why="not on PATH: ${words[0]}"; return 1; }
  approve_words=("${words[@]}")
  ask_helper || return 1
  run_words=("${approve_words[@]}" ${add_words[@]+"${add_words[@]}"})
  shell_line "${run_words[@]}" \
    || { why="it holds a character outside printable ASCII, which this screen cannot show as it runs"; return 1; }
}

if [[ -t 2 && -z "${NO_COLOR:-}" ]]; then
  C_B=$'\033[1m' C_DIM=$'\033[2m' C_ATTN=$'\033[33m' C_KEY=$'\033[1;34m'
  C_ROOT=$'\033[1;36m' C_OK=$'\033[32m' C_OFF=$'\033[0m'
else
  C_B='' C_DIM='' C_ATTN='' C_KEY='' C_ROOT='' C_OK='' C_OFF=''
fi

# The line that runs, drawn the terminal-output way: the program's first path
# segment bold cyan, its name and every option bold blue, what the resume
# helper added dim. It runs in this folder, so there is no cd line.
show_command() {
  local first rest base w q line i n=${#approve_words[@]}
  first=${path#/}; first=${first%%/*}
  rest=${path#/"$first"}; base=${rest##*/}; rest=${rest%/*}
  line="  ${C_ROOT}/${first}${C_OFF}${rest}/${C_KEY}${base}${C_OFF}"
  for (( i = 1; i < ${#run_words[@]}; i++ )); do
    w=${run_words[i]}
    q=$(quote_word "$w")
    if (( i >= n )); then line+=" ${C_DIM}${q}${C_OFF}"
    elif [[ "$w" == -* ]]; then line+=" ${C_KEY}${q}${C_OFF}"
    else line+=" $q"; fi
  done
  printf '%s\n' "$line" >&2
}

# Tell Ghostty which folder this surface is in (OSC 7, the shape Ghostty's
# own shell integration sends: file://<host><path>, the path URL-escaped).
# The integration first reports at the first prompt, and restore runs before
# any prompt: a command it starts, or a question left unanswered when Ghostty
# quits, would leave Ghostty with no folder to save for the surface, and the
# next restore would open it in the default folder, where the note no longer
# starts. So restore reports first, before it starts or asks anything.
report_folder() {
  local LC_ALL=C s=$PWD out='' c i
  for (( i = 0; i < ${#s}; i++ )); do
    c=${s:i:1}
    case "$c" in
      [A-Za-z0-9/._~-]) out+=$c ;;
      *) printf -v c '%%%02X' "'$c"; out+=$c ;;
    esac
  done
  printf '\033]7;file://%s%s\a' "${HOSTNAME:-}" "$out" >&2
}

# Start the noted command, here. The note stays while it runs, so another
# Ghostty quit offers it again; a return with the terminal still there clears
# it. By hand the command's exit status is ours; at shell start it is 0, so
# the startup reads only this tool's own codes (2 declined, 3 edit).
start() {
  local rc=0
  "$path" "${run_words[@]:1}" || rc=$?
  have_terminal && rm -f -- "$record"
  [[ "${1:-}" == restore ]] && exit 0
  exit "$rc"
}

# --- subcommands -------------------------------------------------------------

# A line that is not one line of the accepted words is simply not noted.
note() {
  need_surface
  (( $# == 1 )) || fail "note takes the command line as one argument"
  local line=$1 name s
  [[ "$line" != *$'\n'* ]] || return 0
  tokenize "$line" || return 0
  words=("${tok[@]}")
  program_word "${words[0]}" || return 0
  name=${words[0]##*/}
  for s in "${skip_names[@]}"; do [[ "$name" == "$s" ]] && return 0; done
  type -P -- "${words[0]}" >/dev/null || return 0   # a function or builtin: nothing to start
  file_content "$PWD" "${words[@]}" || fail "the current folder cannot be noted"
  mkdir -p -- "$dir" || fail "cannot create $dir"
  local tmp
  tmp=$(mktemp "$dir/.$surface.XXXXXX") || fail "cannot write in $dir"
  if printf '%s' "$content" >"$tmp" && mv -f -- "$tmp" "$record"; then
    return 0
  fi
  rm -f -- "$tmp"
  fail "cannot write $record"
}

clear_record() {
  need_surface
  have_terminal || return 0
  rm -f -- "$record" || fail "cannot remove $record"
}

# Root side of `a`: sudo shows the command line before it authenticates.
approve() {
  sudo_user approve
  local tmp d
  approval_for "$@" \
    || fail "needs an absolute folder, a program, then arguments in printable ASCII: nothing approved"
  if has_approval "$approved_udir" || has_approval "$declared_udir"; then
    printf '%salready approved%s\n' "$C_DIM" "$C_OFF" >&2
    approval_rows "$1" "$shown" >&2
    return 0
  fi
  # One level at a time, so each folder gets 755 whatever umask sudo passed on.
  for d in "${approvals_dir%/*}" "$approvals_dir" "$approved_udir"; do
    [[ -d "$d" ]] || mkdir -m 755 -- "$d" || fail "cannot create $d"
  done
  tmp=$(mktemp "$approved_udir/.new.XXXXXX") || fail "cannot write in $approved_udir"
  # chmod without --: macOS chmod stops reading options at the mode, so a --
  # after it is a file name. $tmp is absolute, so it never reads as an option.
  if printf '%s' "$content" >"$tmp" && chmod 644 "$tmp" \
     && mv -f -- "$tmp" "$approved_udir/$hash"; then
    printf '%s✓%s approved\n' "$C_OK" "$C_OFF" >&2
    approval_rows "$1" "$shown" >&2
    return 0
  fi
  rm -f -- "$tmp"
  fail "cannot write $approved_udir/$hash"
}

revoke() {
  sudo_user revoke
  approval_for "$@" || fail "needs an absolute folder, a program, then arguments in printable ASCII"
  if ! has_approval "$approved_udir"; then
    has_approval "$declared_udir" \
      && fail "declared by nix-config (remove it there, then deploy): $declared_udir/$hash"
    printf 'command-restore: not approved\n' >&2
    approval_rows "$1" "$shown" >&2
    exit 1
  fi
  rm -f -- "$approved_udir/$hash" || fail "cannot remove $approved_udir/$hash"
  printf '%s✓%s revoked\n' "$C_OK" "$C_OFF" >&2
  approval_rows "$1" "$shown" >&2
  has_approval "$declared_udir" \
    && printf '%sstill approved, declared in: %s%s\n' "$C_ATTN" "$declared_udir" "$C_OFF" >&2
  return 0
}

# Each folder under its path, each approval as its rows. A file that is no
# valid approval, or whose name is not the hash of its content, never matches;
# it is listed as such.
list_approved() {
  local d f n out
  local -a lines
  [[ -t 1 ]] || local C_B='' C_DIM='' C_ATTN='' C_OFF=''
  for d in "$approved_udir" "$declared_udir"; do
    printf '%s%s/%s\n' "$C_DIM" "$d" "$C_OFF"
    n=0
    for f in "$d"/*; do
      [[ -e "$f" || -L "$f" ]] || continue
      n=$((n + 1))
      if read_lines "$f" && (( ${#lines[@]} >= 2 )) \
         && approval_for "${lines[0]}" "${lines[@]:1}" && [[ "${f##*/}" == "$hash" ]]; then
        approval_rows "$(LC_ALL=C tr -d '[:cntrl:]' <<<"${lines[0]}")" "$shown"
      else
        printf '  %s%s: not a valid approval, so it never matches%s\n' "$C_ATTN" \
          "$(LC_ALL=C tr -d '[:cntrl:]' <<<"${f##*/}")" "$C_OFF"
      fi
    done
    (( n > 0 )) || printf '  %snothing approved%s\n' "$C_DIM" "$C_OFF"
  done
}

# Manual start: the human asked, so no prompt.
start_by_hand() {
  need_surface
  read_note || fail "no command noted for this tab or split"
  in_noted_folder || fail "it ran in another folder (cd there, then run command-restore): $(tilde "$cwd")"
  prepare || fail "$why"
  show_command
  start
}

# For e: the line the prompt showed, in the forms the shells read back
# unchanged, for the shell to put on its command line. The note goes: the
# line is the user's now, and running it notes it again.
line_for_shell() {
  need_surface
  read_note || fail "no command noted for this tab or split"
  in_noted_folder || fail "it ran in another folder: $(tilde "$cwd")"
  prepare || fail "$why"
  rm -f -- "$record"
  shell_line "${run_words[@]}"
  printf '%s\n' "$shown"
}

# A row on a restore screen: a folder or a file is a value whose length this
# program does not choose, so each ends a labeled row of its own and no
# sentence or question holds one. One gutter for every screen, the widest
# label (folder:) and two spaces.
row() { # <label> <value>
  printf '%s%-8s%s %s\n' "$C_B" "$1:" "$C_OFF" "$2" >&2
}

# What the question decides about, in the order the question block reads:
# the folder (which an approval would cover too) on its row, then the
# command line itself, the question's own row.
ask_rows() {
  row folder "$(tilde "$cwd")"
  printf '\n' >&2
  show_command
}

# Shell start: silent unless this surface holds a note of a cut-off command.
restore() {
  [[ "$surface" =~ $uuid_re && -f "$record" ]] || exit 0
  if ! read_note; then
    rm -f -- "$record"
    printf '%scommand-restore: dropped an unreadable note (%s)%s\n' \
      "$C_DIM" "$record" "$C_OFF" >&2
    exit 0
  fi
  [[ -t 0 && -t 2 ]] || exit 0              # off-tty there is nobody to ask
  report_folder
  local name=${words[0]##*/}

  # Elsewhere: say where it ran and keep the note. Nothing starts, so no
  # rows: the command ends the first sentence, and the suggestion's cd line
  # names the folder it ran in.
  if ! in_noted_folder; then
    printf '%sThis tab was running a command when it closed: %s%s\n' "$C_DIM" "$name" "$C_OFF" >&2
    printf '%sIt starts only in the folder it ran in. To start it there:%s\n\n' "$C_DIM" "$C_OFF" >&2
    printf '  %scd%s %s\n  %scommand-restore%s\n\n' "$C_KEY" "$C_OFF" \
      "$(LC_ALL=C tr -d '[:cntrl:]' <<<"$cwd")" "$C_KEY" "$C_OFF" >&2
    exit 0
  fi
  # It cannot start: no rows, the reason on its own line, its value last.
  if ! prepare; then
    if (( keep_note )); then
      printf '%sThis tab was running a command when it closed. It does not start now; the note stays:%s\n' \
        "$C_DIM" "$C_OFF" >&2
    else
      rm -f -- "$record"
      printf '%sThis tab was running a command when it closed. It does not start:%s\n' \
        "$C_DIM" "$C_OFF" >&2
    fi
    printf '%s%s%s\n' "$C_DIM" "$why" "$C_OFF" >&2
    exit 0
  fi

  # The approval answered: the rows stand as the record of what starts.
  if is_approved && root_owned_path "$path"; then
    printf '%sThis tab was running a command when it closed. Starting it again.%s\n' \
      "$C_DIM" "$C_OFF" >&2
    ask_rows
    printf '\n' >&2
    start restore
  fi

  # The question names the command line with a noun ("the line above") and
  # holds no value: the line is its row, right above it but for the gate's
  # blank line, and the folder it runs in stands above the line.
  printf '%sThis tab was running a command when it closed.%s\n' "$C_DIM" "$C_OFF" >&2
  ask_rows
  local gate
  printf -v gate '%srun the line above? [%sy%s%s/%sN%s%s]%s%s · %se%s%s edit · %sa%s%s always%s ' \
    "$C_B" "$C_KEY" "$C_OFF" "$C_B" "$C_KEY" "$C_OFF" "$C_B" "$C_OFF" \
    "$C_DIM" "$C_KEY" "$C_OFF" "$C_DIM" "$C_KEY" "$C_OFF" "$C_DIM" "$C_OFF"
  printf '\n%s' "$gate" >&2
  local answer
  while :; do
    if ! IFS= read -r answer; then
      # End of input is no answer: a Ghostty quit or a restart while the
      # gate waits hangs up the terminal, and the read can return before the
      # hangup signal ends this process. Keep the note, so the next shell in
      # this tab asks again.
      printf '\n%skept; the next shell in this tab asks again%s\n' "$C_DIM" "$C_OFF" >&2
      exit 0
    fi
    case "$answer" in
      y|yes) start restore ;;
      e)
        # The startup puts the line on the command line (`line`); the note
        # stays until then.
        printf '%son the command line; Enter runs it%s\n' "$C_DIM" "$C_OFF" >&2
        exit 3
        ;;
      ''|n|no)
        rm -f -- "$record"
        printf '%saborted; the command did not start%s\n' "$C_ATTN" "$C_OFF" >&2
        exit 2
        ;;
      a)
        # sudo shows only the store path and its arguments, so say first
        # what the approval does and where it goes. The command and the
        # folder are the rows just above; only the folder of approvals is
        # new here.
        printf 'An approval starts this command in this folder without asking when the\n' >&2
        printf 'tab comes back. sudo asks next, then adds the approval to the folder.\n' >&2
        (( ${#add_words[@]} > 0 )) \
          && printf '%sThe dim end of the line is not part of it: the resume helper adds that each time.%s\n' \
            "$C_DIM" "$C_OFF" >&2
        row file "$approved_udir/"
        if sudo -- "$0" approve "$cwd" "${approve_words[@]}"; then
          start restore
        fi
        # Back to the same gate. sudo's own screen stood between, so the
        # rows come again, the command line last, so "the line above" names
        # it and the answer has its keys.
        printf '%snot approved; the command did not start%s\n\n' "$C_ATTN" "$C_OFF" >&2
        ask_rows
        printf '\n%s' "$gate" >&2
        ;;
      *)
        # The gate line follows again, without its blank line, so the next
        # answer is typed beside its keys.
        printf '%snot an answer%s\n%s' "$C_ATTN" "$C_OFF" "$gate" >&2
        ;;
    esac
  done
}

main() {
  me=$(/usr/bin/id -un) || fail "cannot tell which user this is"
  lists_for "$me"
  case "${1:-}" in
    '') start_by_hand ;;
    --restore) [[ $# -eq 1 ]] || { usage >&2; exit 1; }; restore ;;
    line) [[ $# -eq 1 ]] || { usage >&2; exit 1; }; line_for_shell ;;
    note) shift; note "$@" ;;
    clear) [[ $# -eq 1 ]] || { usage >&2; exit 1; }; clear_record ;;
    approve) shift; approve "$@" ;;
    revoke) shift; revoke "$@" ;;
    list) [[ $# -eq 1 ]] || { usage >&2; exit 1; }; list_approved ;;
    -h|--help) usage ;;
    *) usage >&2; exit 1 ;;
  esac
}

# Run, unless a test harness sources this file to call its parts.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
