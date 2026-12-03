#!/usr/bin/env bash
# Test harness for nix-config's own programs. Today: command-restore
# (modules/command-restore/command-restore.bash).
#
#   tests/harness.bash [COMMAND-RESTORE]
#
# COMMAND-RESTORE defaults to the repo copy; pass another (a built or the
# deployed one) to check it instead. The file is sourced, never edited: each
# case runs it under `env -i` in a fresh bash, points its folders (approvals,
# helpers) into the fixture, then calls its main. Where a case needs a file
# to count as root-owned (a fixture helper), root_owned_path is replaced by a
# stub that reads a list in the fixture; the real check has cases of its own.
#
# Fixtures live under /private/tmp/nix-config-tests (outside the home folder,
# so the sandbox lets them be built). Cases that need a pty (the restore
# question) skip by name inside the sandbox.
#
# Needs: bash 5, jq, sha256sum, shasum (an independent hash for the file
# names), script (pty cases).
set -euo pipefail
# The single-quoted bash -c bodies expand in the child, on purpose (SC2016);
# ok and nok always return 0 (SC2015).
# shellcheck disable=SC2016,SC2015

printf 'TAP version 14\n'
if (( BASH_VERSINFO[0] < 5 )); then
  printf 'Bail out! bash >= 5 required (running under %s)\n' "$BASH_VERSION"
  exit 2
fi

REPO="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
CR="${1:-$REPO/modules/command-restore/command-restore.bash}"
[[ -f "$CR" ]] || { printf 'Bail out! no such file: %s\n' "$CR"; exit 2; }
CR="$(cd -- "$(dirname -- "$CR")" && pwd)/$(basename -- "$CR")"
for t in jq sha256sum shasum; do
  command -v "$t" >/dev/null || { printf 'Bail out! %s not on PATH\n' "$t"; exit 2; }
done

PREFIX=/private/tmp/nix-config-tests
FIX=$PREFIX/harness
case "$FIX" in "$PREFIX"/?*) ;; *) printf 'Bail out! bad fixture path\n'; exit 2 ;; esac
rm -rf -- "$FIX"
mkdir -p "$FIX"/{bin,home,state,tmp,approvals,declared,helpers,proj,other}
PROJ=$(cd -P "$FIX/proj" && pwd -P)
OTHER=$(cd -P "$FIX/other" && pwd -P)
SURF=11111111-2222-3333-4444-555555555555
REC=$FIX/state/command-restore/$SURF
ME=$(id -un)
TPATH="$FIX/bin:$(dirname "$(command -v bash)"):$(dirname "$(command -v jq)"):$(dirname "$(command -v sha256sum)"):/usr/bin:/bin"

N=0 PASS=0 FAIL=0 SKIPPED=''
tap_desc() { local d=${1//\\/\\\\}; d=${d//#/\\#}; printf '%s' "${d//$'\n'/ }"; }
ok()   { N=$((N + 1)); PASS=$((PASS + 1)); printf 'ok %d - %s\n' "$N" "$(tap_desc "$1")"; }
nok()  { # nok DESC DETAIL
  N=$((N + 1)); FAIL=$((FAIL + 1)); printf 'not ok %d - %s\n' "$N" "$(tap_desc "$1")"
  printf '  ---\n  detail: |\n'; printf '%s\n' "$2" | sed 's/^/    /'; printf '  ...\n'
}
skip() { N=$((N + 1)); SKIPPED+="#   skipped: $1 ($2)"$'\n'; printf 'ok %d - %s # SKIP %s\n' "$N" "$(tap_desc "$1")" "$2"; }

# A stub program: logs each argument on its own line to bin/<name>.log.
stub() {
  printf '#!/bin/sh\nfor a in "$@"; do printf "%%s\\n" "$a"; done >"%s"\n' "$FIX/bin/$1.log" >"$FIX/bin/$1"
  chmod +x "$FIX/bin/$1"
}
stub prog
stub claude

# cr ARG... -- run command-restore's main in PWD; stdout to $OUT, stderr to
# $ERR, exit code to $RC. CR_EXTRA is bash run after the overrides.
OUT=$FIX/out ERR=$FIX/err
cr() {
  RC=0
  env -i PATH="$TPATH" HOME="$FIX/home" XDG_STATE_HOME="$FIX/state" TMPDIR="$FIX/tmp" \
    GHOSTTY_SURFACE_ID="$SURF" NO_COLOR=1 CR_FIX="$FIX" CR_EXTRA="${CR_EXTRA:-}" \
    CR_DIR="${CWD:-$PROJ}" bash -c '
      cd "$CR_DIR" || exit 99
      source "$1"; shift
      approvals_dir=$CR_FIX/approvals
      declared_dir=$CR_FIX/declared
      helpers_dir=$CR_FIX/helpers
      # Fixture files are yours, not root'"'"'s: count the ones listed as root-owned.
      root_owned_path() { grep -qxF -- "$1" "$CR_FIX/root-owned" 2>/dev/null; }
      eval "$CR_EXTRA"
      main "$@"' _ "$CR" "$@" >"$OUT" 2>"$ERR" || RC=$?
}
in_proj() { cr "$@"; }
put_note() { mkdir -p "$FIX/state/command-restore"; printf '%s\n' "$@" >"$REC"; }
note_is() { # note_is DESC LINE... (expected file lines, or NONE)
  local desc=$1; shift
  local want got
  if [[ "$1" == NONE ]]; then
    if [[ -e "$REC" ]]; then nok "$desc" "noted: $(cat "$REC")"; else ok "$desc"; fi
    return
  fi
  want=$(printf '%s\n' "$@"; printf x)
  got=$( { cat "$REC" 2>/dev/null || true; }; printf x)
  if [[ "$got" == "$want" ]]; then ok "$desc"; else nok "$desc" "want: ${want%x}got: ${got%x}"; fi
}
note() { rm -f "$REC"; cr note "$1"; }
has()  { if grep -qF -- "$2" "$1"; then ok "$3"; else nok "$3" "no '$2' in: $(cat "$1")"; fi; }
rc_is() { if [[ "$RC" == "$1" ]]; then ok "$2"; else nok "$2" "exit $RC, want $1; stderr: $(cat "$ERR")"; fi; }
log_is() { # log_is NAME DESC LINE...
  local name=$1 desc=$2; shift 2
  local want got
  want=$( (( $# == 0 )) || printf '%s\n' "$@"; printf x)
  got=$( { cat "$FIX/bin/$name.log" 2>/dev/null || true; }; printf x)
  if [[ "$got" == "$want" ]]; then ok "$desc"; else nok "$desc" "want: ${want%x}got: ${got%x}"; fi
}

printf '# note: which lines are kept\n'
note "prog a b"
note_is "plain words are noted, folder first" "$PROJ" prog a b
note "  prog   a  "
note_is "extra spaces between words are not words" "$PROJ" prog a
note "prog 'a b' \"c d\""
note_is "single and double quotes keep a space inside one word" "$PROJ" prog "a b" "c d"
note "prog '' x"
note_is "an empty quoted word is kept as an empty line" "$PROJ" prog "" x
note "prog '!x' \"it's\""
note_is "! inside single quotes, ' inside double quotes" "$PROJ" prog '!x' "it's"
note "prog --model=haiku a=b"
note_is "= inside a word is plain" "$PROJ" prog --model=haiku a=b
note "prog =ls"
note_is "a word starting with = is not noted (zsh expands it)" NONE
note "prog \"hi!\""
note_is "! inside double quotes is not noted (zsh history)" NONE
note "prog *.txt"
note_is "a glob is not noted" NONE
note "prog \$HOME"
note_is "a variable is not noted" NONE
note "prog ~/x"
note_is "a tilde is not noted" NONE
note "prog \"\$x\""
note_is "\$ inside double quotes is not noted" NONE
note "prog 'a\\b'"
note_is "a backslash inside single quotes is not noted (fish escapes)" NONE
note "prog a'b'"
note_is "a word joined to quotes is not noted" NONE
note "prog 'a'\"b\""
note_is "two quoted parts in one word are not noted" NONE
note "prog 'a	b'"
note_is "a tab inside quotes is not noted (control character)" NONE
if [[ ! -s "$ERR" ]]; then ok "and quietly: the shell hook prints nothing"
else nok "and quietly: the shell hook prints nothing" "$(cat "$ERR")"; fi
mkdir -p "$FIX/tab	dir"
rm -f "$REC"; CWD="$FIX/tab	dir" cr note "prog a"
note_is "a command in a folder holding a tab is not noted" NONE
put_note "$FIX/tab	dir" prog a
CWD="$FIX/tab	dir" cr line
rc_is 1 "a note whose folder holds a tab is not read"
note "prog a; prog b"
note_is "a ; is not noted" NONE
note "prog a"$'\n'"prog b"
note_is "a multi-line line is not noted" NONE
note "nosuchprogram a"
note_is "a name not on PATH is not noted" NONE
note "command-restore"
note_is "command-restore itself is not noted" NONE
note "'prog' a"
note_is "a quoted program name is noted as its word" "$PROJ" prog a
note "-x prog"
note_is "a line starting with an option is not noted" NONE
note "claude 'fix the build'"
note_is "claude lines are noted whole, prompt included" "$PROJ" claude "fix the build"
note "prog café"
note_is "non-ASCII is not a plain word" NONE
note "prog 'café'"
note_is "non-ASCII in quotes is noted (A2: saved, not started)" "$PROJ" prog "café"

printf '# reading a note back: line and a start by hand\n'
put_note "$PROJ" prog --flag "a b" "it's" "" '=x' '!y'
in_proj line
rc_is 0 "line succeeds"
if [[ "$(cat "$OUT")" == "prog --flag 'a b' \"it's\" '' '=x' '!y'" ]]; then
  ok "line prints the forms the shells read back unchanged"
else
  nok "line prints the forms the shells read back unchanged" "$(cat "$OUT")"
fi
[[ -e "$REC" ]] && nok "line forgets the note" "still there" || ok "line forgets the note"

put_note "$PROJ" prog --flag "a b" ""
rm -f "$FIX/bin/prog.log"
in_proj
rc_is 0 "a start by hand runs the noted command"
log_is prog "the program gets each noted word as one argument" --flag "a b" ""
has "$ERR" "prog --flag 'a b' ''" "the start shows the line it runs"

put_note "$PROJ" "prog a b"
in_proj line
rc_is 1 "an old note (words joined on one line) is not read"
put_note "$PROJ" "prog a b"
in_proj --restore
has "$ERR" "dropped an unreadable note" "restore drops an old note and says so"
[[ -e "$REC" ]] && nok "the old note is gone" "still there" || ok "the old note is gone"

printf 'x' >"$REC"
in_proj line
rc_is 1 "a note without a final newline is not read"

put_note "$PROJ" prog "a	b"
in_proj line
rc_is 1 "a note holding a tab in a word is not read"

put_note relative prog
in_proj line
rc_is 1 "a note with a relative folder is not read"

put_note "$PROJ" prog x
CWD=$OTHER cr
rc_is 1 "a start by hand elsewhere refuses"
has "$ERR" "it ran in another folder" "it says where the command ran"

put_note "$PROJ" prog "café"
in_proj line
rc_is 1 "a line with a word outside printable ASCII does not start (A2)"
has "$ERR" "outside printable ASCII" "it says why"
[[ -e "$REC" ]] && ok "the note stays when line refuses" || nok "the note stays when line refuses" "gone"

printf '# resume helpers\n'
helper() { # helper NAME BODY: a helper script; listed as root-owned
  printf '#!/bin/sh\n%s\n' "$2" >"$FIX/helpers/$1"
  chmod +x "$FIX/helpers/$1"
  printf '%s\n' "$FIX/helpers/$1" >"$FIX/root-owned"
}
helper claude 'printf "%s\n" "$@" >"'"$FIX"'/helper.args"; printf %s "{\"keep\":[\"--model\",\"haiku\"],\"add\":[\"--resume\",\"abc\"]}"'
put_note "$PROJ" claude --model haiku "fix it"
rm -f "$FIX/bin/claude.log"
in_proj
rc_is 0 "a program with a helper starts"
log_is claude "it runs what the helper keeps, then what it adds" --model haiku --resume abc
if [[ "$(cat "$FIX/helper.args")" == $'--restore-args\n--\n--model\nhaiku\nfix it' ]]; then
  ok "the helper gets --restore-args -- and the noted arguments"
else
  nok "the helper gets --restore-args -- and the noted arguments" "$(cat "$FIX/helper.args")"
fi
put_note "$PROJ" claude --model haiku "fix it"
in_proj line
if [[ "$(cat "$OUT")" == "claude --model haiku --resume abc" ]]; then ok "line shows the helper's line"
else nok "line shows the helper's line" "$(cat "$OUT")"; fi

helper_case() { # helper_case DESC JSON-OR-BODY WANT-RC WANT-ERR [raw]
  if [[ "${5:-}" == raw ]]; then helper claude "$2"; else helper claude "printf %s '$2'"; fi
  put_note "$PROJ" claude --model haiku "fix it"
  rm -f "$FIX/bin/claude.log"
  in_proj
  if [[ "$RC" == "$3" ]] && grep -qF -- "$4" "$ERR" && [[ ! -e "$FIX/bin/claude.log" || "$3" == 0 ]]; then
    ok "$1"
  else
    nok "$1" "exit $RC; stderr: $(cat "$ERR")"
  fi
}
helper_case "a helper cannot add an argument to the kept part" \
  '{"keep":["--model","sonnet"],"add":[]}' 1 "put an argument into the noted line"
helper_case "a helper cannot reorder the kept part" \
  '{"keep":["haiku","--model"],"add":[]}' 1 "put an argument into the noted line"
helper_case "a helper may keep the same word twice only if it was noted twice" \
  '{"keep":["haiku","haiku"],"add":[]}' 1 "put an argument into the noted line"
helper_case "an extra key is not an answer" \
  '{"keep":[],"add":[],"x":1}' 1 "gave no valid answer"
helper_case "a missing key is not an answer" \
  '{"keep":[]}' 1 "gave no valid answer"
helper_case "a number in a list is not an answer" \
  '{"keep":[],"add":[1]}' 1 "gave no valid answer"
helper_case "a control character in a string is not an answer" \
  '{"keep":[],"add":["a\tb"]}' 1 "gave no valid answer"
helper_case "two objects are not an answer" \
  '{"keep":[],"add":[]}{"keep":[],"add":[]}' 1 "gave no valid answer"
helper_case "text that is not JSON is not an answer" \
  'keep everything' 1 "gave no valid answer"
helper_case "a non-ASCII added word does not start" \
  '{"keep":[],"add":["café"]}' 1 "outside printable ASCII"
helper_case "exit 1 shows the helper's reason" \
  'echo "no session here" >&2; exit 1' 1 "no session here" raw
helper_case "another exit is a failure" \
  'exit 2' 1 "failed (exit 2)" raw
helper_case "an empty keep and add runs the bare program" \
  '{"keep":[],"add":[]}' 0 "claude"
log_is claude "the bare program got no arguments"

helper claude 'printf %s "{\"keep\":[],\"add\":[\"\"]}"'
put_note "$PROJ" claude x
rm -f "$FIX/bin/claude.log"
in_proj
log_is claude "an added empty word arrives as one empty argument" ""

helper claude 'printf %s "{\"keep\":[],\"add\":[]}"'
: >"$FIX/root-owned"
put_note "$PROJ" claude x
rm -f "$FIX/bin/claude.log"
in_proj
rc_is 1 "a helper that is not root-owned is not run"
has "$ERR" "not a root-owned program" "it says so"

rm -f "$FIX/helpers/claude"
put_note "$PROJ" claude x
rm -f "$FIX/bin/claude.log"
in_proj
log_is claude "with no helper the noted line runs as it is" x

printf '# approvals\n'
# The file name must be the SHA-256 of the content; shasum computes it here,
# independently of the program's sha256sum. Nix's builtins.hashString
# "sha256" gives the same hex for the same text.
approval_file() { # approval_file DIR LINE...: write one approval, print its path
  local text h
  text=$(printf '%s\n' "${@:2}"; printf x); text=${text%x}
  h=$(printf '%s' "$text" | shasum -a 256); h=${h%% *}
  mkdir -p "$1/$ME"
  printf '%s' "$text" >"$1/$ME/$h"
  printf '%s\n' "$1/$ME/$h"
}
approved() { # approved FOLDER WORD...: exit code of is_approved for that line
  RC=0
  env -i PATH="$TPATH" HOME="$FIX/home" CR_FIX="$FIX" bash -c '
    source "$1"; shift
    approvals_dir=$CR_FIX/approvals; declared_dir=$CR_FIX/declared
    lists_for "$(id -un)"
    cwd=$1; shift; approve_words=("$@")
    is_approved' _ "$CR" "$@" >/dev/null 2>&1 || RC=$?
}
f=$(approval_file "$FIX/approvals" "$PROJ" prog --flag "a b")
approved "$PROJ" prog --flag "a b"; rc_is 0 "an approval file named by its hash matches its line"
approved "$OTHER" prog --flag "a b"; rc_is 1 "it does not match another folder"
approved "$PROJ" prog --flag a b; rc_is 1 "it does not match other words"
approved "$PROJ" prog --flag "a b" x; rc_is 1 "it does not match a longer line"
printf 'tampered\n' >>"$f"
approved "$PROJ" prog --flag "a b"; rc_is 1 "a file whose content differs from its name never matches"
rm -f "$f"
approval_file "$FIX/declared" "$PROJ" weechat >/dev/null
approved "$PROJ" weechat; rc_is 0 "a declared approval matches too"

rm -rf "$FIX/approvals" "$FIX/declared"; mkdir -p "$FIX/approvals" "$FIX/declared"
approval_file "$FIX/approvals" "$PROJ" prog "a b" >/dev/null
mkdir -p "$FIX/approvals/$ME"; printf '%s\nprog\n' "$PROJ" >"$FIX/approvals/$ME/notahash"
in_proj list
has "$OUT" "prog 'a b'" "list shows an approval as its command line"
has "$OUT" "notahash: not a valid approval" "list names a file that never matches"
has "$OUT" "nothing approved" "list says when a folder is empty"

in_proj approve "$PROJ" prog
rc_is 1 "approve refuses without sudo"
has "$ERR" "run it with sudo" "it says how"
skip "approve writes a file named by its hash" "needs sudo; run by hand"

printf '# root-owned check (the real one)\n'
RC=0; bash -c 'source "$1"; root_owned_path /bin/ls' _ "$CR" || RC=$?
rc_is 0 "a system program is root-owned"
RC=0; bash -c 'source "$1"; root_owned_path "$2"' _ "$CR" "$FIX/bin/prog" || RC=$?
rc_is 1 "a program in a folder you own is not"

printf '# the restore question (pty)\n'
if script -q /dev/null true </dev/null >/dev/null 2>&1; then
  pty() { # pty INPUT ARG...: run main under a pty, input from a file
    RC=0
    (cd "$PROJ" && printf '%s' "$1" | env -i PATH="$TPATH" HOME="$FIX/home" XDG_STATE_HOME="$FIX/state" \
      TMPDIR="$FIX/tmp" GHOSTTY_SURFACE_ID="$SURF" NO_COLOR=1 CR_FIX="$FIX" TERM=dumb \
      script -q /dev/null bash -c '
        source "$1"; shift
        approvals_dir=$CR_FIX/approvals; declared_dir=$CR_FIX/declared; helpers_dir=$CR_FIX/helpers
        root_owned_path() { grep -qxF -- "$1" "$CR_FIX/root-owned" 2>/dev/null; }
        main "$@"' _ "$CR" "$@" >"$OUT" 2>&1) || RC=$?
  }
  put_note "$PROJ" prog x; rm -f "$FIX/bin/prog.log"
  pty $'n\n' --restore
  has "$OUT" "run the line above?" "the question shows"
  [[ -e "$REC" ]] && nok "n drops the note" "still there" || ok "n drops the note"
  put_note "$PROJ" prog x
  pty '' --restore
  has "$OUT" "kept; the next shell in this tab asks again" "no answer keeps the note"
  printf '%s\n' "$FIX/bin/prog" >"$FIX/root-owned"
  approval_file "$FIX/approvals" "$PROJ" prog x >/dev/null
  put_note "$PROJ" prog x; rm -f "$FIX/bin/prog.log"
  pty '' --restore
  has "$OUT" "Starting it again" "an approved line starts without asking"
  log_is prog "it ran with its words" x
  helper claude 'echo "nothing to resume" >&2; exit 1'
  put_note "$PROJ" claude x
  pty '' --restore
  has "$OUT" "nothing to resume" "restore shows a helper's reason"
  [[ -e "$REC" ]] && nok "a helper's exit 1 drops the note" "still there" || ok "a helper's exit 1 drops the note"
  helper claude 'exit 2'
  put_note "$PROJ" claude x
  pty '' --restore
  [[ -e "$REC" ]] && ok "a failing helper keeps the note" || nok "a failing helper keeps the note" "gone"
else
  for d in "the question shows" "n drops the note" "no answer keeps the note" \
           "an approved line starts without asking" "restore shows a helper's reason" \
           "a helper's exit 1 drops the note" "a failing helper keeps the note"; do
    skip "$d" "needs a pty; run sandbox-off"
  done
fi

printf '1..%d\n' "$N"
printf '# %d pass, %d fail\n' "$PASS" "$FAIL"
[[ -z "$SKIPPED" ]] || printf '%s' "$SKIPPED"
(( FAIL == 0 ))
