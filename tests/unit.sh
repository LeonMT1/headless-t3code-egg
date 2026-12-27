#!/bin/bash
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

if [ $# = 0 ]; then
  pids=(); logs="$(mktemp -d)"; failed=0
  for part in lifecycle update failures ssh tools access clean stats; do "$0" "$part" > "$logs/$part" 2>&1 & pids+=($!); done
  for pid in "${pids[@]}"; do wait "$pid" || failed=1; done
  cat "$logs"/*; rm -rf -- "${logs:?}"
  [ "$failed" = 0 ] && echo "All passed." || echo "Some tests failed."
  exit "$failed"
fi

T="$(mktemp -d)"
trap 'kill $(jobs -p) 2>/dev/null; rm -rf -- "${T:?}"' EXIT
fails=0
check() { if "${@:2}"; then echo "ok    $1"; else echo "FAIL  $1"; fails=$((fails + 1)); fi; }
has() { grep -qF -- "$2" "$1"; }
lacks() { ! has "$1" "$2"; }
wait_for() { local i; for ((i = 0; i < 100; i++)); do has "$1" "$2" && return 0; sleep 0.2; done; echo "--- $1"; cat "$1"; return 1; }

mkdir -p "$T/bin" "$T/dist" "$T/sys/etc/skel" "$T/cgroup"
echo 'skel' | tee "$T/sys/etc/skel/.bashrc" > "$T/sys/etc/skel/.profile"
tar -C "$T/sys" -cf "$T/dist/system.tar.zst" .
mkdir -p "$T/helpers/usr/local/lib"
echo new > "$T/helpers/usr/local/lib/t3vm-chmod.so"
tar -C "$T/helpers" -cf "$T/dist/helpers.tar" usr
cp "$ROOT/vm/provision.sh" "$ROOT/vm/vm" "$ROOT/vm/clean.py" "$ROOT/vm/agent-note.md" "$T/dist/"
echo $((3 * 1024 * 1024 * 1024)) > "$T/cgroup/memory.max"
echo $((1024 * 1024 * 1024)) > "$T/cgroup/memory.current"
echo 'inactive_file 536870912' > "$T/cgroup/memory.stat"
echo '150000 100000' > "$T/cgroup/cpu.max"
echo "some avg10=0" > "$T/cgroup/cpu.pressure"
echo 512 > "$T/cgroup/pids.max"; echo 42 > "$T/cgroup/pids.current"

cat > "$T/bin/zstd" <<'S'
#!/bin/sh
shift; exec cat "$@"
S
cat > "$T/bin/proot" <<'S'
#!/bin/bash
binds=()
while :; do case "$1" in
  -r|-w|-i) shift 2 ;; -b) binds+=("$2"); shift 2 ;; --kill-on-exit) shift ;; *) break ;;
esac; done
args=("$@")
for b in "${binds[@]}"; do case "$b" in
  *:/run/t3vm|*:/opt/t3vm/provision.sh|*:/opt/t3vm/vm) args=("${args[@]//"${b##*:}"/"${b%%:*}"}") ;;&
  *:/run/t3vm) export T3VM_RUN="${b%%:*}" ;;
  *:/root) export HOME="${b%%:*}" ;;
esac; done
export PATH="$HOME/.local/bin:$(dirname "$0"):/usr/bin:/bin"
"${args[@]}"
S
cat > "$T/bin/curl" <<'S'
#!/bin/bash
D="$(dirname "$0")/.."
case "$*" in
  *well-known*) [ -e "$D/healthy" ] ;;
  *t3.codes*)
    [ ! -e "$D/offline" ] || exit 6
    while [ "$1" != -o ]; do shift; done
    if [ -e "$D/broken" ]; then echo 'echo "tar: no space" >&2; exit 2' > "$2"; exit; fi
    cat > "$2" <<I
mkdir -p "\$HOME/.local/bin" "\$HOME/.t3/runtime/versions/9.9.9"
cp "$D/bin/fake-t3" "\$HOME/.local/bin/t3"
echo "Installed T3 Code 9.9.9 (\${T3CODE_VERSION:-\${T3CODE_CHANNEL:-stable}})"
I
    ;;
  *claude.ai*) echo 'printf "#!/bin/sh\n" > "$HOME/.local/bin/claude"; chmod +x "$HOME/.local/bin/claude"' ;;
esac
S
cat > "$T/bin/fake-t3" <<S
#!/bin/bash
echo "\$*" >> "$T/t3-calls"
case "\$*" in
  --version) echo "t3 v9.9.9" ;;
  serve*) trap 'echo graceful > "$T/t3-stopped"; exit 0' TERM
    env > "$T/t3-env"; echo "Token: STARTUPTOKEN"; touch "$T/healthy"; while :; do sleep 0.1; done ;;
  update*0.0.0) echo "ERROR no release"; echo "    at file.mjs:1"; exit 1 ;;
  update*) { cat "\$0"; echo "# \$*"; } > "\$0.new"; chmod +x "\$0.new"; mv "\$0.new" "\$0" ;;
  "status --json") echo '{"connect": {"enabled": false}}' ;;
  "connect --for"*) printf 'noise\n{\n"status":"pending","code":"AB-12","for":"y***@example.com"\n}\n' ;;
  "connect request status"*) printf '{"status":"%s","code":"AB-12","for":"y***@example.com"}\n' "\$(cat "$T/request" 2>/dev/null || echo pending)" ;;
  "auth pairing create"*) printf '{\n"pairUrl": "%s/pair#token=XYZ"\n}\n' "\$5" ;;
esac
S
ln -s "$T/dist/vm" "$T/bin/vm"
cat > "$T/bin/dropbear" <<S
#!/bin/bash
echo "\$*" > "$T/dropbear-calls"; trap 'exit 0' TERM; while :; do sleep 0.1; done
S
cat > "$T/bin/dropbearkey" <<'S'
#!/bin/sh
[ "$1" = -y ] && echo "Fingerprint: SHA256:FAKE" || :
S
command -v jq >/dev/null || cat > "$T/bin/jq" <<'S'
#!/usr/bin/python3
import json, sys
try: value = json.load(sys.stdin)
except ValueError: sys.exit(0 if "-r" in sys.argv else 4)
path, _, default = sys.argv[2].partition(" // ")
for key in path.strip(".").split("."): value = (value or {}).get(key)
if sys.argv[1] == "-e": sys.exit(0 if value else 1)
if value is None: value = None if default == "empty" else json.loads(default)
if value is not None: print(value)
S
chmod +x "$T"/bin/*

start() {
  OUT="$T/$1.out"; mkfifo "$T/$1.in"; rm -f "$T/healthy" "$T/t3-stopped" "$T/t3-calls"
  env --default-signal=INT PATH="$T/bin:$PATH" T3VM_PROOT="$T/bin/proot" T3VM_HOME="$T/home" T3VM_DIST="$T/dist" T3VM_CGROUP="$T/cgroup" \
    SERVER_IP=203.0.113.5 SERVER_PORT=25565 SECRET_PANEL_VAR=leak "${@:2}" "$ROOT/vm/start.sh" < "$T/$1.in" > "$OUT" 2>&1 &
  PID=$!; exec 9> "$T/$1.in"
}
say() { echo "$1" >&9; }
finish() { wait "$PID"; CODE=$?; exec 9>&-; }

run_dir() { RUN_DIR="$(sed -n 's/^PROOT_TMP_DIR=//p' "$T/t3-env")"; }

part_lifecycle() {
echo "# first start"
mkdir -p "$T/home/.vm/home/.t3/runtime/versions/1.0.0"
echo "disk_mb=20480" > "$T/home/.vm-limits.properties"
start first INSTALL_CLAUDE=1 INSTALL_CODEX=0 T3_EMAIL=you@example.com
wait_for "$OUT" "T3 Code is ready"
run_dir
check "asks to join the account and shows the code" wait_for "$OUT" "the code is AB-12"
check "counts a part of a core as one" has "$OUT" "2 CPU core(s)"
check "warns about a low process limit" has "$OUT" "only 512 processes"
check "listens on loopback only by default" has "$T/t3-calls" "serve --host 127.0.0.1 --port 3773"
check "keeps panel variables out of the VM" lacks "$T/t3-env" SECRET_PANEL_VAR
check "sets no Android SDK path without an SDK" lacks "$T/t3-env" ANDROID_HOME
check "keeps the vm command's mount point" test -e "$T/home/.vm/system/opt/t3vm/vm"
check "skips agents that are off" lacks "$OUT" "Installing codex"
check "SSH stays off without a key" test ! -e "$T/dropbear-calls"
check "removes old T3 Code versions" test ! -e "$T/home/.vm/home/.t3/runtime/versions/1.0.0"
check "keeps pairing tokens out of the console" lacks "$OUT" STARTUPTOKEN
check "keeps the VM's files private" test "$(stat -c %a "$T/home/.vm")" = 700
check "reports free memory without cache" grep -q 'MemAvailable: *2621440 kB' "$RUN_DIR/meminfo"
say status; check "status shows usage" wait_for "$OUT" "512 of 3072 MB"
say status; check "status shows the panel's disk limit" wait_for "$OUT" "of 20480 MB"
say pair; check "pair explains that direct access is off" wait_for "$OUT" "Direct access is off"
kill -INT "$PID"; finish
check "T3 Code got to shut down" test -e "$T/t3-stopped"

echo "# restart"
SYS="$T/home/.vm/system"
rm "$SYS/usr/local/lib/t3vm-chmod.so" "$SYS/etc/ld.so.preload"; mkdir -p "$SYS/etc/apt/apt.conf.d"; touch "$SYS/etc/apt/apt.conf.d/docker-clean"
mkdir "$T/home/.vm/home/android-sdk"
start second T3_EMAIL=you@example.com T3_VERSION=1.2.3
wait_for "$OUT" "the code is AB-12"
check "does not file a second request" lacks "$T/t3-calls" "connect --for"
check "updates its helpers in an older system" grep -qx new "$SYS/usr/local/lib/t3vm-chmod.so"
check "loads the permission helper there" test "$(cat "$SYS/etc/ld.so.preload")" = /usr/local/lib/t3vm-chmod.so
check "removes the package cleanup there" test ! -e "$SYS/etc/apt/apt.conf.d/docker-clean"
check "tells agents where the Android SDK is" has "$T/t3-env" ANDROID_HOME=/root/android-sdk
check "installs an exact version" has "$OUT" "(1.2.3)"
check "tells agents about the vm command, once" test "$(grep -c "vm help" "$T/home/.vm/home/.claude/CLAUDE.md")" = 1
say stop; finish; check "the stop command works" test "$CODE" = 0

echo "# disk space stand-in"
if command -v gcc >/dev/null && gcc -Wall -Wextra -Werror -shared -fPIC -o "$T/disk.so" "$ROOT/vm/diskspace.c"; then
  limited_df() { T3VM_DISK_FILE="$T/disk" LD_PRELOAD="$T/disk.so" df -k --output=size,used "$1" | tail -n 1 | xargs; }
  echo "1048576 262144" > "$T/disk"
  check "df shows the limit" test "$(limited_df /)" = "1048576 262144"
  check "df leaves RAM disks alone" test "$(limited_df /dev/shm)" = "$(df -k --output=size,used /dev/shm | tail -n 1 | xargs)"
  rm "$T/disk"; check "df works without a limit" test "$(limited_df / | cut -d' ' -f1)" = "$(df -k --output=size / | tail -n 1 | xargs)"
else check "compiles vm/diskspace.c" false; fi

echo "# sudo stand-in"
check "sudo runs the command" test "$("$ROOT/vm/sudo" -E -u root A=1 sh -c 'echo $A')" = 1
check "sudo passes on failure" bash -c '! "$0" -- false' "$ROOT/vm/sudo"
}

part_update() {
echo "# update"
count() { local i; for ((i = 0; i < 100; i++)); do [ "$(grep -c -- "$2" "$1")" = "$3" ] && return 0; sleep 0.2; done; return 1; }
update_inside() { HOME="$T/home/.vm/home" "$T/home/.vm/home/.local/bin/t3" update; }
start update
wait_for "$OUT" "T3 Code is ready"
say "update 0.0.0"
check "says when an update fails" wait_for "$OUT" "T3 Code was not updated"
check "hides the stack trace" lacks "$OUT" "at file.mjs"
sleep 3; check "keeps running then" count "$T/t3-calls" ^serve 1
say "'/root/.local/bin/t3' update --base-dir '/root/.t3' 0.1.18"
check "accepts the command T3 Code shows" wait_for "$T/t3-calls" "update --base-dir /root/.t3 0.1.18"
check "restarts into the new version" count "$T/t3-calls" ^serve 2
check "stops the old one cleanly" test -e "$T/t3-stopped"
check "is ready again" count "$OUT" "T3 Code is ready" 2
say update; check "updates without a version" count "$T/t3-calls" ^serve 3
count "$OUT" "T3 Code is ready" 3
update_inside
check "notices an update made inside the VM" count "$T/t3-calls" ^serve 4
count "$OUT" "T3 Code is ready" 4
sleep 5; check "restarts only once per update" count "$T/t3-calls" ^serve 4
say stop; finish; check "stops afterwards" test "$CODE" = 0
start pinned T3_VERSION=1.2.3
wait_for "$OUT" "T3 Code is ready"
say update; check "respects a fixed version" wait_for "$OUT" "fixed to T3 Code 1.2.3"
check "does not update then" lacks "$T/t3-calls" update
update_inside
check "warns that a fixed version comes back" wait_for "$OUT" "still says version 1.2.3"
say stop; finish
}

part_failures() {
echo "# failed first install"
touch "$T/broken"
start broken
check "shows why T3 Code could not be installed" wait_for "$OUT" "tar: no space"
finish; check "stops when T3 Code is missing" test "$CODE" = 1
rm "$T/broken"
echo "# rejected request, offline, crash"
echo rejected > "$T/request"; touch "$T/offline"
mkdir -p "$T/home/.vm/home/.local/bin"; cp "$T/bin/fake-t3" "$T/home/.vm/home/.local/bin/t3"
echo you@example.com > "$T/home/.vm/connect-email"
start third DIRECT_ACCESS=1 T3_EMAIL=you@example.com PUBLIC_URL=https://vm.example.com
wait_for "$OUT" "https://vm.example.com/pair#token=XYZ"
check "does not repeat a rejected request" lacks "$T/t3-calls" "connect --for"
check "starts offline with the installed version" has "$OUT" "Starting the installed version"
run_dir
kill -KILL "$(cat "$RUN_DIR/pid")"; finish
check "reports a T3 Code crash as a crash" test "$CODE" = 1
}

part_ssh() {
echo "# SSH"
KEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPanelKey me@laptop"
mkdir -p "$T/home/.vm/home/.ssh"
printf 'ssh-ed25519 OLD t3vm-panel\nssh-ed25519 MINE own\n' > "$T/home/.vm/home/.ssh/authorized_keys"
start fourth SSH_KEY="$KEY" SSH_PORT=25566
check "prints the host key" wait_for "$OUT" "SHA256:FAKE"
check "replaces the old panel key and keeps others" test "$(cut -d' ' -f2 "$T/home/.vm/home/.ssh/authorized_keys" | xargs)" = "MINE AAAAC3NzaC1lZDI1NTE5AAAAIPanelKey"
say stop; finish
start fifth SSH_KEY='command="x" ssh-ed25519 AAAA' SSH_PORT=25566
check "rejects a key with options" wait_for "$OUT" "SSH is off: the SSH key"
say stop; finish
start sixth SSH_KEY="$KEY"
wait_for "$OUT" "ssh -p 25565 root@203.0.113.5"
say setup; wait_for "$OUT" "SETUP - How"
say direct; wait_for "$OUT" "SETUP - Direct access"; say default
wait_for "$OUT" "direct access uses port 25565"
say 25566; check "SSH moves to the second port" wait_for "$OUT" "ssh -p 25566 root@203.0.113.5"
say "direct off"; wait_for "$OUT" "Direct access is off."
say stop; finish
rm -f "$T/home/.vm/settings"
start sixth-b SSH_KEY="$KEY" SSH_PORT=25565 DIRECT_ACCESS=1
check "rejects the main port" wait_for "$OUT" "SSH is off: T3 Code uses port 25565"
say stop; finish
}

part_stats() {
echo "# stats"
local db="$T/t3/userdata/statev2.sqlite" out="$T/stats.out"
stats() { PATH="$T/bin:$PATH" T3CODE_HOME="$T/t3" HOME="$T/stats-home" TZ=UTC "$ROOT/vm/vm" stats "$@" > "$out" 2>&1; }
row() { tr -s ' ' < "$out" | grep -qxF -- " $1"; }
refused() { ! stats "$@"; }
mkdir -p "$T/t3/userdata" "$T/stats-home"
refused; check "explains a missing database" has "$out" "no data yet"
sqlite3 "$db" <<'Q'
.output /dev/null
pragma journal_mode = wal;
.output
create table projection_projects (project_id, title);
create table orchestration_v2_projection_threads (thread_id, project_id);
create table orchestration_v2_projection_runs (thread_id, status, requested_at);
create table orchestration_v2_projection_messages (role, created_at, payload_json);
create table orchestration_v2_projection_turn_items (type, updated_at);
create table orchestration_v2_projection_provider_turns (thread_id, started_at, completed_at, payload_json);
insert into projection_projects values ('p1', 'shop' || char(9) || char(27) || 'app'), ('p2', 'blog');
insert into orchestration_v2_projection_threads values ('t1', 'p1'), ('t2', 'p2');
create temp table at as select strftime('%Y-%m-%dT%H:%M:%fZ', 'now', 'start of day') as today, strftime('%Y-%m-%dT%H:%M:%fZ', 'now', 'start of day', '-7 days') as old;
insert into orchestration_v2_projection_runs select 't1', 'completed', today from at union all select 't1', 'running', today from at union all select 't2', 'failed', old from at;
insert into orchestration_v2_projection_messages select 'user', today, '{"createdBy":"user"}' from at union all select 'user', today, '{"createdBy":"agent"}' from at;
insert into orchestration_v2_projection_turn_items select 'command_execution', today from at union all select 'file_change', today from at;
insert into orchestration_v2_projection_provider_turns
  select 't1', today, strftime('%Y-%m-%dT%H:%M:%fZ', today, '+90.5 seconds'), '{"model":"model-a","tokenUsage":{"inputTokens":999,"promptCacheTtlMs":3600000},"turnTokenUsage":{"inputTokens":1000000,"cachedInputTokens":900000,"cacheCreationTokens":60000,"outputTokens":5000,"reasoningTokens":2000,"otherUsage":{"inputTokens":3000,"outputTokens":1000}}}' from at
  union all select 't1', today, null, '{"model":"model-a","tokenUsage":{"inputTokens":999}}' from at
  union all select 't2', old, old, '{"turnTokenUsage":{"models":["model-b"],"inputTokens":2000000,"outputTokens":1000}}' from at;
Q
cat > "$T/bin/curl" <<S
#!/bin/bash
echo "\$*" >> "$T/price-calls"
[ -e "$T/prices" ] || exit 6
while [ "\$1" != -o ]; do shift; done; cp "$T/prices" "\$2"
S
chmod +x "$T/bin/curl"
check "reads the database" stats
check "works without prices" row "No price for 3.0M tokens"
check "shows no cost then" row "1 2.0M 0 1.0K - model-b"
echo '<html>' > "$T/prices"
check "survives a broken price list" stats
check "does not keep it" test ! -e "$T/stats-home/.t3vm/prices.json"
cat > "$T/prices" <<'Q'
{"sample_spec": {"input_cost_per_token": "text"},
 "model-a": {"input_cost_per_token": 0.00001, "output_cost_per_token": 0.0001, "cache_read_input_token_cost": 0.000001, "cache_creation_input_token_cost": 0.00002, "cache_creation_input_token_cost_above_1hr": 0.00005},
 "reseller/model-b": {"input_cost_per_token": 1, "output_cost_per_token": 1},
 "openai/model-b": {"input_cost_per_token": 0.000001, "output_cost_per_token": 0.001}}
Q
check "gets prices" stats
check "prices each kind of token" row "1 1.0M 900.0K 5.0K \$4.80 model-a"
check "uses the price for long cache writes" row "Cache write \$3.00"
check "shows what the cache saved" row "Cache read \$0.90 (\$8.10 saved by the cache)"
check "prefers the maker's price" row "1 2.0M 0 1.0K \$3.00 model-b"
check "adds up the cost" row "Total \$7.80"
check "says that subagents have no price" row "No price for 4.0K tokens"
: > "$T/price-calls"; stats
check "keeps prices for a day" test ! -s "$T/price-calls"
echo '{"usagePriceOverrides": {"model-a": {"inputCostPerMillionTokens": 1, "outputCostPerMillionTokens": 200}}, "usageModelAliases": {"model-b": "model-a"}}' > "$T/t3/userdata/settings.json"
stats; check "uses custom prices from T3 Code" row "1 1.0M 900.0K 5.0K \$2.00 model-a"
check "uses model aliases from T3 Code" row "1 2.0M 0 1.0K \$2.20 model-b"
rm "$T/t3/userdata/settings.json" "$T/stats-home/.t3vm/prices.json" "$T/prices"
echo '{"fetchedAtMs": 1, "document": {"model-b": {"input_cost_per_token": 0.000002, "output_cost_per_token": 0}}}' > "$T/t3/userdata/usage-model-rates.json"
stats; check "uses the price list T3 Code saved" row "1 2.0M 0 1.0K \$4.00 model-b"
touch -d '3 days ago' "$T/t3/userdata/usage-model-rates.json"
stats; check "uses an old list when offline" row "1 2.0M 0 1.0K \$4.00 model-b"
check "adds up all tokens once" row "Total 3.0M"
check "splits input by cache" row "New input 2.0M"
check "lists models" has "$out" model-b
check "counts failed runs" row "Runs 3 (1 completed, 1 failed)"
check "limits the days" stats 7
check "leaves out older turns" lacks "$out" model-b
check "adds subagents to the total" row "Total 1.0M"
check "shows new input without the cached part" row "New input 40.0K"
check "shows the cache share" row "Cache read 900.0K (90% of input)"
check "shows subagent tokens" row "Subagents etc. 4.0K"
check "says what is not counted" row "Not counted 1 running or unreported turn"
check "counts only the user's messages" row "Your messages 1"
check "adds up agent time" row "Agent time 1m 30s"
check "cleans project names" row "1 1.0M 900.0K 5.0K - shop app"
check "includes the eighth day" stats 08
check "finds the older turn there" has "$out" model-b
check "rejects a wrong number of days" refused "1;x"
check "rejects zero days" refused 0
sqlite3 "$db" 'delete from orchestration_v2_projection_provider_turns; delete from orchestration_v2_projection_runs'
check "works without any turns" stats
check "shows zero tokens then" row "Total 0"
sqlite3 "$db" 'drop table orchestration_v2_projection_runs'
check "fails when T3 Code changed its database" refused
check "says why" has "$out" "no such table"
}

part_tools() {
echo "# databases, tools and GitHub"
cat > "$T/bin/apt-get" <<S
#!/bin/bash
echo "\$*" >> "$T/apt-calls"
[ -e "$T/apt-fails" ] && { echo "E: no such package"; exit 100; }
[ -e "$T/apt-locked" ] && { rm "$T/apt-locked"; echo "E: Could not get lock /var/lib/apt/lists/lock."; exit 100; }
[[ "\$*" != *mariadb-server* ]] || cp "$T/bin/fake-mariadb" "$T/bin/mariadbd"
S
cat > "$T/bin/fake-mariadb" <<S
#!/bin/bash
echo started >> "$T/mariadb-calls"; touch "$T/mariadb-up"
trap 'rm "$T/mariadb-up"; echo stopped >> "$T/mariadb-calls"; exit 0' TERM; while :; do sleep 0.1; done
S
cat > "$T/bin/mariadb-admin" <<S
#!/bin/bash
[ -e "$T/mariadb-up" ]
S
printf '#!/bin/sh\n' > "$T/bin/mariadb-install-db"
cat > "$T/bin/gh" <<S
#!/bin/bash
hosts="\$HOME/.config/gh/hosts.yml"
case "\$*" in
  "auth token"*) [ -e "\$hosts" ] ;;
  "auth login"*) echo "! First copy your one-time code: AB12-CD34" >&2; echo "Open this URL to continue in your web browser: https://github.com/login/device" >&2
    [ ! -e "$T/gh-denied" ] || { echo "failed to authenticate via web browser: denied" >&2; exit 1; }
    mkdir -p "\${hosts%/*}"; printf 'github.com:\n    user: octo\n    oauth_token: SECRETTOKEN\n' > "\$hosts" ;;
  "api user"*) [ -e "\$hosts" ] && printf 'octo\tOcto Cat\t1+octo@users.noreply.github.com\n' ;;
esac
S
printf '#!/bin/sh\n' > "$T/bin/dpkg"
chmod +x "$T"/bin/*
touch "$T/gh-denied"
start seventh
wait_for "$OUT" "SETUP - How do you want"
say nonsense; check "a wrong answer gets a hint" wait_for "$OUT" "Unknown command 'nonsense'"
say connect; wait_for "$OUT" "SETUP - T3 Connect"
say nonsense; check "rejects a wrong email" wait_for "$OUT" "'nonsense' is not an email address"
say status; check "commands work during setup" wait_for "$OUT" "Memory:"
say you@example.com; wait_for "$OUT" "the code is AB-12"
wait_for "$OUT" "SETUP - GitHub"
check "GitHub waits for a yes" lacks "$OUT" "sign-in code"
say yes
wait_for "$OUT" "GitHub sign-in code: AB12-CD34"
check "reports a refused sign-in" wait_for "$OUT" "GitHub sign-in did not finish"
check "setup goes on after GitHub" wait_for "$OUT" "SETUP - Extras"
rm "$T/gh-denied"; say github; check "the github command signs in" wait_for "$OUT" "Signed in to GitHub as octo"
check "sets the Git identity" test "$(HOME="$T/home/.vm/home" git config --global user.email)" = "1+octo@users.noreply.github.com"
check "keeps the GitHub token out of the console" lacks "$OUT" SECRETTOKEN
touch "$T/apt-fails"; say "run vm install mariadb nope"
check "explains a failed install" wait_for "$OUT" "E: no such package"
rm "$T/apt-fails"; say "mariadb wrong"; check "rejects an unknown extra" wait_for "$OUT" "Unknown command 'mariadb'"
touch "$T/apt-locked"; say "mariadb, mariadb"; wait_for "$OUT" "Setup is finished"
check "an install waits for another one to finish" wait_for "$OUT" "mariadb is running: mysql://root@127.0.0.1:3306"
check "rejects unknown names" wait_for "$OUT" "Unknown name 'nope'"
say status; check "status lists databases" wait_for "$OUT" "Databases: mariadb"
check "status shows the GitHub user" wait_for "$OUT" "GitHub:    octo"
say stop; finish
check "stopping the VM stops the database cleanly" has "$T/mariadb-calls" stopped
start eighth
wait_for "$OUT" "mariadb is running"
wait_for "$OUT" "T3 Code is ready"
say "run vm stop mariadb"; wait_for "$OUT" "mariadb is stopped"
check "a finished setup does not return" lacks "$OUT" "SETUP -"
say setup; check "the setup command starts again" wait_for "$OUT" "SETUP - How do you want"
say skip; check "skip moves on and passes the GitHub login" wait_for "$OUT" "SETUP - Extras"
check "does not ask for GitHub again" lacks "$OUT" "SETUP - GitHub"
say stop; finish
start ninth
wait_for "$OUT" "T3 Code is ready"; say "run vm list"; say "stats 0"
check "the stats command reaches the VM" wait_for "$OUT" "Usage: vm stats"
check "a stopped database stays off" wait_for "$OUT" "mariadb    stopped"
say stop; finish
rm "$T/home/.vm/setup-done"
start tenth T3_EMAIL=you@example.com
check "an unfinished setup returns" wait_for "$OUT" "SETUP - Extras"
check "access set in the panel is not asked again" lacks "$OUT" "SETUP - How"
say "skip all"; check "skip all ends the setup" wait_for "$OUT" "Setup is finished"
say stop; finish
}

part_access() {
echo "# access chosen in the setup"
KEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAISetupKey me@laptop"
start eleventh
wait_for "$OUT" "SETUP - How do you want"
say help; check "help lists the vm commands" wait_for "$OUT" "vm install <name>"
say "ssh, direct,connect"
wait_for "$OUT" "SETUP - Direct access"
say "vm.example.com"; check "rejects a bad address" wait_for "$OUT" "is not an address"
say "https://vm.example.com/"
check "direct access starts at once" wait_for "$OUT" "https://vm.example.com/pair#token=XYZ"
check "T3 Code now listens on the port" has "$T/t3-calls" "serve --host 0.0.0.0"
wait_for "$OUT" "paste your public key"
say "not a key"; check "rejects a bad key" wait_for "$OUT" "is not one public key"
say "$KEY"; wait_for "$OUT" "SSH needs a second one"
say 25566; check "SSH starts at once" wait_for "$OUT" "ssh -p 25566 root@vm.example.com"
check "the key from setup may log in" has "$T/home/.vm/home/.ssh/authorized_keys" AAAAC3NzaC1lZDI1NTE5AAAAISetupKey
wait_for "$OUT" "SETUP - T3 Connect"
say "skip all"; wait_for "$OUT" "Setup is finished"
say stop; finish
start twelfth DIRECT_ACCESS=0 SSH_KEY= SSH_PORT= PUBLIC_URL=
check "both stay on after a restart" wait_for "$OUT" "ssh -p 25566 root@vm.example.com"
check "direct access stays on" has "$T/t3-calls" "serve --host 0.0.0.0"
wait_for "$OUT" "T3 Code is ready"
run_dir; read -r SSH_PID < "$RUN_DIR/ssh-pid"
say "ssh off"; wait_for "$OUT" "SSH is off."
check "ssh off stops SSH" bash -c '! kill -0 "$0" 2>/dev/null' "$SSH_PID"
say "direct off"; wait_for "$OUT" "Direct access is off."
sleep 1; check "direct off closes the port" test "$(grep serve "$T/t3-calls" | tail -n 1 | cut -d' ' -f3)" = 127.0.0.1
say stop; finish
}

part_clean() {
echo "# cleanup"
R="$T/root"; H="$T/home/.vm/home"; V="$H/.local/share/claude/versions"; A="$R/var/cache/apt/archives"
S="$R/tmp/claude-0/project"
DEAD="dead-$$-$RANDOM" # a unique name, because any process that mentions it would protect it
mkdir -p "$R"/tmp/{"$DEAD",repo/.git,open,cwd,arg,mixed/deep,socket} "$S"/{old,new} "$R/var/tmp/$DEAD" "$A/partial" "$V" \
  "$H/.local/bin" "$H/.npm/_cacache/"{tmp/half,content-v2} "$H/projects/app/node_modules" "$T/run"
touch "$R/tmp/$DEAD/file" "$R/tmp/claude-skill-1.zip" "$R/tmp/with space" "$R/tmp/server.pid" "$R/tmp/open/file" "$R/tmp/relative.sh" "$A/a.deb" "$A/partial/b.deb" "$S/old/file" "$H/projects/keep"
ln -s "$H/projects" "$R/tmp/link"
python3 -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$R/tmp/socket/s"
for version in 1.0 2.0 3.0; do echo "$version" > "$V/$version"; done
touch -d '3 days ago' "$V/1.0"; touch -d '2 days ago' "$V/2.0"; ln -s "$V/2.0" "$H/.local/bin/claude"
sleep 1.1; BEFORE="$(date +%s.%N)"; sleep 0.1
touch -d '1 year ago' "$R/tmp/mixed/deep/unpacked" "$A/downloading.deb"; touch "$S/new/file"
sleep 60 3< "$R/tmp/open/file" & (cd "$R/tmp/cwd" && exec sleep 60) & (exec -a "x --dir=$R/tmp/arg" sleep 60) &
(cd "$R/tmp" && exec bash -c 'sleep 60; :' relative.sh) &
sleep 0.3
clean() { HOME="$H" T3VM_RUN="$T/run" T3VM_ROOT="$R" T3VM_CLEAN_BEFORE="$BEFORE" "$ROOT/vm/vm" clean "$@" > "$T/clean.out" 2>&1; }
gone() { local path; for path in "$@"; do [ ! -e "$path" ] || { echo "still there: $path"; return 1; }; done; }
kept() { local path; for path in "$@"; do [ -e "$path" ] || { echo "missing: $path"; return 1; }; done; }

clean --dry-run
check "a dry run lists leftovers" has "$T/clean.out" "$R/tmp/$DEAD"
check "a dry run removes nothing" kept "$R/tmp/$DEAD/file" "$A/a.deb" "$V/1.0"
clean off; clean auto
check "clean off stops the automatic cleanup" kept "$R/tmp/$DEAD/file"
clean on; clean auto
check "removes abandoned temporary files" gone "$R/tmp/$DEAD" "$R/tmp/with space" "$R/tmp/claude-skill-1.zip" "$R/var/tmp/$DEAD" "$S/old"
check "removes links, not what they lead to" kept "$H/projects/keep"
check "removes downloaded packages and broken downloads" gone "$A/a.deb" "$A/partial/b.deb" "$H/.npm/_cacache/tmp/half"
check "removes only Claude Code versions older than the current one" gone "$V/1.0"
check "keeps the current and newer versions" kept "$V/2.0" "$V/3.0"
check "keeps files that processes use" kept "$R/tmp/open" "$R/tmp/cwd" "$R/tmp/arg" "$R/tmp/relative.sh"
check "keeps new files with an old date" kept "$R/tmp/mixed/deep/unpacked" "$A/downloading.deb" "$S/new/file"
check "keeps repositories, sockets and PID files" kept "$R/tmp/repo/.git" "$R/tmp/socket/s" "$R/tmp/server.pid"
check "keeps caches and projects" kept "$H/.npm/_cacache/content-v2" "$H/projects/app/node_modules"
clean; check "a second run finds nothing" has "$T/clean.out" "Nothing to clean up"

mkdir -p "$R/tmp/later"; BEFORE="$(($(date +%s) + 60))"
sed -i "2i export T3VM_ROOT='$R' T3VM_CLEAN_BEFORE='$BEFORE'" "$T/dist/vm"
start thirteenth T3VM_CLEAN_AFTER=0
check "the VM cleans up by itself" wait_for "$OUT" "leftover(s)"
check "that removes leftovers" gone "$R/tmp/later"
say stop; finish
}

"part_$1"
exit "$((fails > 0))"
