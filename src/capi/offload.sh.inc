# The steps of one `run_on_hand` call, which `offload.zig` runs on two hands as
# `bash -c SCRIPT zeptos STEP ROOT KEY ...`. Each prints `ok` and its fields, or `error` and a
# reason for the model. It runs in bash 3.2 and with the BSD tools of macOS.
#
# The user's index, HEAD, branches, and stash never change. A step's files are in the git
# directory's `zeptos`, named after the call's KEY, and its refs in `refs/worktree/zeptos`.
step=$1 root=$2 key=$3
shift 3
chunk=393216

fail() {
  printf 'error %s\n' "$*"
  exit 0
}
# A command that `g` runs reads no lock, asks nothing, and fetches nothing.
g() {
  LC_ALL=C GIT_NO_LAZY_FETCH=1 GIT_OPTIONAL_LOCKS=0 GIT_TERMINAL_PROMPT=0 \
    GIT_AUTHOR_NAME=zeptos GIT_AUTHOR_EMAIL=zeptos@localhost \
    GIT_COMMITTER_NAME=zeptos GIT_COMMITTER_EMAIL=zeptos@localhost \
    git -c core.quotePath=true -c core.fsmonitor=false -c gc.auto=0 "$@"
}
i() { GIT_INDEX_FILE=$index g "$@"; }
# The tree of every file git tracks or does not ignore, through `index`.
snapshot() { i add -A . 2>"$call.err" && i write-tree 2>>"$call.err"; }
why() { tail -n 3 "$call.err" 2>/dev/null | tr '\n' ' '; }
encode() { base64 | tr -d '\n'; }
decode() {
  if [ "$(printf 'Zg==' | base64 -d 2>/dev/null)" = f ]; then base64 -d; else base64 -D; fi
}
piece() { dd if="$call.out" bs=$chunk skip="$1" count=1 2>/dev/null | encode; }
size() { wc -c <"$1" | tr -d ' '; }
# Reads the last piece of a pack from stdin and adds the pack's objects.
receive() {
  decode >>"$call.in" || fail 'The files arrived damaged.'
  [ -s "$call.in" ] || return 0
  g index-pack --fix-thin --stdin <"$call.in" >/dev/null 2>"$call.err" ||
    fail "git could not read the copied files: $(why)"
}
# Packs commit $1 without what its parent $2 holds.
pack() {
  printf '%s\n^%s\n' "$1" "$2" |
    g pack-objects --revs --thin --stdout -q >"$call.out" 2>"$call.err"
}
# The file that git holds while it writes ref $1. A git that is killed leaves it, and every later
# write of the ref then fails.
reflock() { printf '%s.lock' "$(g rev-parse --git-path "$refs/$1")"; }
# When process $1 started, as its system states it, and nothing for one that ended. Linux counts
# from the boot, where `ps` rounds to a wall clock that can step.
started() {
  if [ -r /proc/self/stat ]; then
    sed 's/.*) //' "/proc/$1/stat" 2>/dev/null | awk '$1 != "Z" { print $20 }'
  else
    LC_ALL=C TZ=UTC ps -o stat= -o lstart= -p "$1" 2>/dev/null |
      awk '$1 !~ /^Z/ { print $2, $3, $4, $5, $6 }'
  fi
}
# Whether the lock $1, `PID KEY START`, names a process that ended.
dead() {
  now=$(started "${1%% *}")
  [ -z "$now" ] || [ "$now" != "$(printf '%s\n' "$1" | cut -d ' ' -f 3-)" ]
}
# Waits for the calls before this one. A lock whose process ended passes to its heir: of the calls
# that find it, the one that first links `KEY.heir`. An heir that ended has an heir too. Only the
# last heir replaces the lock, and only one that still names the first dead call, so a slow call
# never takes a live lock away.
lock() {
  printf '%s %s %s\n' $$ "$key" "$(started $$)" >"$call.lock"
  missing=0
  until ln "$call.lock" "$dir/lock" 2>/dev/null; do
    first=$(cat "$dir/lock" 2>/dev/null) held=$first passed=
    missing=$((missing + 1))
    [ -z "$held" ] || missing=0
    [ $missing -lt 100 ] || fail 'The workspace could not be locked.'
    while [ -n "$held" ] && dead "$held"; do
      heir=${held#* } heir=${heir%% *}
      passed="$passed $heir"
      if ln "$call.lock" "$dir/$heir.heir" 2>/dev/null; then
        if [ "$(cat "$dir/lock" 2>/dev/null)" = "$first" ]; then
          ln "$call.lock" "$call.next" && mv -f "$call.next" "$dir/lock" ||
            fail 'The workspace could not be locked.'
          for heir in $passed; do rm -f "$dir/$heir.heir"; done
          break 2
        fi
        rm -f "$dir/$heir.heir"
        break
      fi
      held=$(cat "$dir/$heir.heir" 2>/dev/null)
    done
    sleep 0.1
  done
  trap 'rm -f "$dir/lock"' EXIT
}

command -v git >/dev/null || fail 'git is not installed there.'
cd -- "$root" 2>/dev/null || fail "The directory $root does not exist."
if ! top=$(g rev-parse --show-toplevel 2>&1); then
  # A workspace that only holds a clone, as `git clone` in an empty workspace leaves it. `*/` skips
  # hidden directories, where tools such as nvm keep clones of their own.
  only=
  for one in */; do
    [ -e "$one.git" ] || continue
    [ -z "$only" ] || fail "$root holds more than one git repository, so none can be chosen."
    only=$root/${one%/}
  done
  [ -n "$only" ] || fail "$root is not a git repository: $top"
  root=$only
  cd -- "$root" && top=$(g rev-parse --show-toplevel 2>&1) || fail "$root is not a git repository: $top"
fi
dir=$(g rev-parse --absolute-git-dir)/zeptos
cd -- "$top" && mkdir -p "$dir" || fail "$dir could not be created."
call=$dir/$key
refs=refs/worktree/zeptos
# A cut call leaves its files, which the next day's first call removes.
find "$dir" -name '*.*' -type f -mtime +1 -exec rm -f {} + 2>/dev/null

case $step in
# snapshot HAND: the tree, the commit HAND ran last, and commits HAND may have.
snapshot)
  index=$call.index
  cp "$(g rev-parse --git-path index)" "$index" 2>/dev/null
  tree=$(snapshot) || fail "git could not read the workspace: $(why)"
  last=$(g rev-parse -q --verify "$refs/$1^{commit}")
  printf 'ok %s\n%s\n' "$tree" "${last:--}"
  g rev-list -n 1000 HEAD 2>/dev/null
  ;;

# have: the first commit of stdin that is here. The first line is what the brain thinks ran last.
have)
  read -r last
  synced=$(g rev-parse -q --verify "$refs/synced^{commit}")
  if [ "$last" != "$synced" ]; then
    last=$(sed 's/$/^{commit}/' | g cat-file --batch-check='%(objectname) %(objecttype)' |
      awk '$2 == "commit" { print $1; exit }')
  fi
  [ -n "$last" ] || fail 'Its workspace shares no commit with this one, so it is not a clone of this repository.'
  printf 'ok %s\n' "$last"
  ;;

# pack TREE BASE MAX: a commit of TREE on BASE, its pack's size, and the pack's first piece.
pack)
  commit=$(g commit-tree "$1" -p "$2" -m zeptos) || fail 'git could not store the workspace.'
  pack "$commit" "$2" || fail "git could not pack the changed files: $(why)"
  bytes=$(size "$call.out")
  [ "$bytes" -le "$3" ] ||
    fail "The files that changed here take $bytes bytes compressed, above the limit of $3."
  printf 'ok %s %s\n' "$commit" "$bytes"
  piece 0
  ;;

# get N: piece N of the pack `pack` or `run` wrote.
get)
  echo ok
  piece "$1"
  ;;

# put: adds stdin to the pack that `run` or `land` reads.
put)
  decode >>"$call.in" || fail 'The files arrived damaged.'
  echo ok
  ;;

# run COMMIT MAX COMMAND: brings the workspace to COMMIT, runs COMMAND, and packs what it changed.
# An `error` means that COMMAND did not run.
run)
  lock
  receive
  index=$dir/index
  was=$(g rev-parse -q --verify "$refs/synced^{tree}")
  if [ -z "$was" ]; then
    was=$(g rev-parse -q --verify 'HEAD^{tree}')
    cp "$(g rev-parse --git-path index)" "$index" 2>/dev/null
  fi
  # Only the holder of the workspace writes these two, so their lock files are a dead call's.
  rm -f "$index.lock" "$(reflock synced)"
  tree=$(snapshot) || fail "git could not read its workspace: $(why)"
  # A call that was cut leaves `running`, and its half-made changes give way to this call's files.
  if [ ! -e "$dir/running" ] && [ "$tree" != "$was" ]; then
    fail "Its workspace has changes of its own, which this call would overwrite: $(
      g diff-tree -r --name-only --no-renames "$was" "$tree" | head -n 5 | tr '\n' ' ')"
  fi
  : >"$dir/running"
  i read-tree --reset -u "$1" 2>"$call.err" || fail "git could not write the files: $(why)"
  g update-ref "$refs/synced" "$1" 2>"$call.err" || fail "git could not write its ref: $(why)"
  (cd -- "$root" && exec bash -c "$3") </dev/null >"$call.log" 2>&1
  status=$?
  result=$1 bytes=0
  if ! tree=$(snapshot); then
    bytes=-1
  elif [ "$tree" != "$(g rev-parse "$1^{tree}")" ]; then
    if result=$(g commit-tree "$tree" -p "$1" -m zeptos) && pack "$result" "$1" &&
      g update-ref "$refs/synced" "$result" 2>"$call.err"; then
      bytes=$(size "$call.out")
    else
      result=$1 bytes=-1
    fi
  fi
  [ "$bytes" = -1 ] || rm -f "$dir/running"
  printf 'ok %s %s %s %s\n' "$status" "$(size "$call.log")" "$result" "$bytes"
  tail -c 30000 "$call.log" | encode
  echo
  [ "$bytes" -gt "$2" ] || [ "$bytes" -le 0 ] || piece 0
  rm -f "$call.log" "$call.in" "$call.lock"
  ;;

# land HAND TREE RESULT: applies what the command changed since TREE, but no path that also
# changed here, all or nothing.
land)
  receive
  index=$call.index
  try=0
  while :; do
    here=$(snapshot) || fail "git could not read the workspace: $(why)"
    g diff-tree -r --no-renames --no-abbrev "$2" "$here" >"$call.mine"
    g diff-tree -r --no-renames --no-abbrev "$2" "$3" >"$call.theirs"
    : >"$call.kept"
    awk -F '\t' -v mine="$call.mine" -v kept="$call.kept" '
      BEGIN { while ((getline < mine) > 0) { split($1, a, " "); held[$2] = a[2] " " a[4] } }
      {
        split($1, a, " ")
        if (a[1] == ":160000" || a[2] == "160000") next
        if ($2 in held) { if (held[$2] != a[2] " " a[4]) print $2 > kept }
        else if (a[2] == "000000") print "0 " a[4] "\t" $2
        else added = added a[2] " " a[4] "\t" $2 "\n"
      }
      # A path that was a directory is free only once its files are gone.
      END { printf "%s", added }' "$call.theirs" >"$call.next"
    cp "$index" "$call.merged"
    index=$call.merged
    i update-index --index-info <"$call.next" 2>"$call.err" && next=$(i write-tree 2>>"$call.err") ||
      fail "git could not merge the changes: $(why)"
    index=$call.index
    # A file that changes between the snapshot and here stops the whole step, which starts again.
    i read-tree -m -u "$here" "$next" 2>"$call.err" && break
    try=$((try + 1))
    [ $try -lt 5 ] || fail "git could not write the files: $(why)"
  done
  # The changes are here already, and without the ref the next call only copies more. Another call
  # can be writing it now, so only an old lock file is a dead call's.
  find "$(reflock "$1")" -mmin +1 -exec rm -f {} + 2>/dev/null
  g update-ref "$refs/$1" "$3" 2>/dev/null
  echo ok
  report() {
    count=$(wc -l <"$1" | tr -d ' ')
    [ "$count" -gt 0 ] || return 0
    printf '\n%s\n' "$2"
    head -n 50 "$1"
    [ "$count" -le 50 ] || printf '... and %s more\n' $((count - 50))
  }
  g diff-tree -r --no-renames --name-status "$here" "$next" >"$call.next"
  report "$call.next" 'Files the command changed, now changed here too:'
  report "$call.kept" 'Files that also changed here while the command ran, so this workspace kept its own version:'
  rm -f "$call".*
  ;;
esac
