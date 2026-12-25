#!/bin/bash
set -u
IMAGE="$1"
T="$(mktemp -d -p "${RUNNER_TEMP:-/var/tmp}")"
NAME="t3vm-smoke-$$"
OUT="$T/console"
fails=0
runs=0
trap 'docker rm -f "$NAME" >/dev/null 2>&1; sudo rm -rf -- "${T:?}"' EXIT
check() { if "${@:2}"; then echo "ok    $1"; else echo "FAIL  $1"; fails=$((fails + 1)); fi; }
wait_for() {
  local end=$((SECONDS + $1))
  until grep -qE -- "$2" "$OUT"; do
    if [ "$SECONDS" -gt "$end" ] || ! kill -0 "$PID" 2>/dev/null; then echo "--- console"; tail -n 40 "$OUT"; return 1; fi
    sleep 1
  done
}
start() {
  rm -f "$T/in"; mkfifo "$T/in"; : > "$OUT"
  docker run --rm -i --name "$NAME" --user 988:988 --read-only --tmpfs /tmp:rw,exec,nosuid,size=100M \
    --security-opt no-new-privileges "${KERNEL[@]}" --memory 3g --cpus 2 --pids-limit 2048 \
    --cap-drop setpcap --cap-drop mknod --cap-drop audit_write --cap-drop net_raw --cap-drop dac_override \
    --cap-drop fowner --cap-drop fsetid --cap-drop net_bind_service --cap-drop sys_chroot --cap-drop setfcap \
    --cap-drop sys_ptrace \
    -v "$T/server:/home/container" -p 127.0.0.1:25565:25565 -p 127.0.0.1:25566:25566 \
    -e SERVER_IP=127.0.0.1 -e SERVER_PORT=25565 -e SERVER_MEMORY=3072 -e DIRECT_ACCESS="$DIRECT" -e INSTALL_BROWSER=1 "${AGENT_SWITCHES[@]}" -e SSH_PORT="$SECOND_PORT" -e SSH_KEY="$(cat "$T/key.pub")" \
    "$IMAGE" < "$T/in" > "$OUT" 2>&1 &
  PID=$!; exec 9> "$T/in"
}
stop() { docker kill --signal SIGINT "$NAME" >/dev/null; wait "$PID"; CODE=$?; exec 9>&-; }
vm() { echo "run $1" >&9; }
logs() {
  df -h "$T"
  sudo sh -c 'tail -n 40 "$1"/server/.vm/ssh.log "$1"/server/.vm/home/.t3vm/*.log' _ "$T"
}
try() {
  runs=$((runs + 1))
  vm "{ $3; } && echo run-$runs-ok || echo run-$runs-failed"
  wait_for "$2" "^run-$runs-(ok|failed)" && grep -q "^run-$runs-ok" "$OUT" && echo "ok    $1" && return
  echo "FAIL  $1"; fails=$((fails + 1))
}
installed() {
  wait_for "$2" "\\[vm\\] ($1 is $3|Could not install $1|$1 did not start)" && grep -qE "\\[vm\\] $1 is $3" "$OUT" && return
  echo "FAIL  $1 is $3"; fails=$((fails + 1))
  sudo tail -n 40 "$T/server/.vm/home/.t3vm/install-$1.log"
  return 1
}

KERNEL=()
DIRECT=1
SECOND_PORT=25566
AGENT_SWITCHES=()
for agent in CLAUDE CODEX OPENCODE ANTIGRAVITY KIRO PI MUSE FX; do AGENT_SWITCHES+=(-e "INSTALL_$agent=1"); done
ssh-keygen -q -t ed25519 -N '' -f "$T/key"
SSH_OPTIONS=(-i "$T/key" -o IdentitiesOnly=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR)
ssh_vm() { timeout 60 ssh -p 25566 "${SSH_OPTIONS[@]}" root@127.0.0.1 "$@"; }
# shellcheck disable=SC2016
OWNER_CHECK='pid=$(jq .pid ~/.t3/userdata/server-runtime.json); [ "$(ps -o ruid= -o uid= -p "$pid" | xargs)" = "$(id -u) $(id -u)" ]'
password_refused() { ! timeout 20 ssh -p 25566 -o BatchMode=yes -o PubkeyAuthentication=no -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@127.0.0.1 true 2>/dev/null; }

mkdir "$T/server"; echo disk_mb=20480 > "$T/server/.vm-limits.properties"; sudo chown -R 988:988 "$T/server"
start
check "first start becomes ready" wait_for 420 "T3 Code is ready"
[ "$fails" = 0 ] || { logs; exit 1; }
check "prints a pairing link" wait_for 60 "http://127.0.0.1:25565/pair#token="
check "T3 Code answers on the server's port" curl -fsS -o /dev/null http://127.0.0.1:25565/.well-known/t3/environment
vm 'echo "user=$(id -u) cores=$(nproc) mem=$(free -m | awk "/^Mem/ {print \$2}")"'
check "VM is root and sees its own limits" wait_for 30 "user=0 cores=2 mem=3072"
# shellcheck disable=SC2016
vm 'for i in $(seq 60); do [ -s /run/t3vm/disk ] && break; sleep 1; done; echo "disk=$(df -k --output=size / | tail -n 1 | xargs)"'
check "VM sees its own disk limit" wait_for 90 "^disk=20971520"
try "T3 Code reports that limit too" 30 'grep -q diskspace "/proc/$(cat /run/t3vm/pid)/maps"'
try "VM sees its own CPU pressure" 30 '[ "$(stat -c %d:%i /proc/pressure/cpu)" = "$(stat -c %d:%i /sys/fs/cgroup/cpu.pressure)" ]'
for command in claude codex opencode agy kiro-cli pi muse fx; do
  try "$command runs" 60 "$command --version </dev/null >/dev/null"
done
check "SSH login finds t3" ssh_vm 'bash -lc "command -v t3"'
check "T3 Code's SSH mode would reuse the server" ssh_vm "bash -lc '$OWNER_CHECK'"
# shellcheck disable=SC2016
FULL_ACCESS='HOME=$(mktemp -d) claude --dangerously-skip-permissions -p hi </dev/null 2>&1 | grep -q "Not logged in" && echo full-access-works'
check "Claude Code allows full access as root" ssh_vm "bash -lc '$FULL_ACCESS'"
check "the vm command outlives other processes" ssh_vm 'vm help >/dev/null'
check "SFTP works" bash -c 'echo "ls projects" | timeout 60 sftp -P 25566 "$@" root@127.0.0.1 >/dev/null' _ "${SSH_OPTIONS[@]}"
check "SSH refuses logins without a key" password_refused
try "apt installs packages" 240 'until sudo apt-get update -qq; do sleep 3; done; sudo apt-get install -y -qq cowsay >/dev/null && dpkg -s cowsay | grep Status'
try "git works in projects" 60 'cd ~/projects && git init -q demo && cd demo && echo hi > file && git add . && git -c user.name=t -c user.email=t@t commit -qm x'
check "project files belong to the server's user" test "$(stat -c %u "$T/server/projects/demo/file")" = 988
echo 'vm install postgres redis mariadb' >&9
for name in postgres redis mariadb; do installed "$name" 300 running; done
try "databases install and answer" 60 'psql -h 127.0.0.1 -U postgres -c "create table kept(x int)" && redis-cli set kept yes && mariadb -h 127.0.0.1 -u root -e "create database kept"'
try "languages install" 900 'vm install go rust bun java php && go version && cargo --version && bun --version && javac --version && composer --version'
if installed browser 600 installed; then
  try "the browser takes a screenshot" 120 'echo "<h1>hi</h1>" > /tmp/page.html && chromium --headless --screenshot=/tmp/page.png file:///tmp/page.html && file /tmp/page.png | grep -q PNG'
fi
# shellcheck disable=SC2016
CLEANUP='unused="$(mktemp -d)"; used="$(mktemp -d)"; script="$(mktemp -p /tmp)"; echo "sleep 300; :" > "$script"; (cd "$used" && exec sleep 300) & (cd /tmp && exec bash "${script##*/}") & sleep 3; T3VM_CLEAN_BEFORE="$(date +%s)" vm clean && [ ! -e "$unused" ] && [ -e "$used" ] && [ -e "$script" ] && claude --version && chromium --version'
try "cleanup removes leftovers and spares what is in use" 120 "$CLEANUP"
echo github >&9
check "GitHub sign-in shows a code" wait_for 30 "GitHub sign-in code: [A-Z0-9]{4}-[A-Z0-9]{4}"
check "GitHub sign-in shows where to enter it" wait_for 30 "https://github.com/login/device"
stop; check "stops cleanly" test "$CODE" = 0

curl -fsSL --retry 3 https://raw.githubusercontent.com/moby/profiles/main/seccomp/default.json \
  | jq '.syscalls |= (map(.names -= ["fchmodat2"]) + [{names: ["fchmodat2"], action: "SCMP_ACT_ERRNO", errnoRet: 38}])' > "$T/old-kernel.json"
KERNEL=(--security-opt "seccomp=$T/old-kernel.json")
sudo rm -rf -- "$T/server/.vm/home/.t3/runtime/versions"
sudo rm -f -- "$T"/server/.vm/system/usr/local/lib/t3vm-*.so "$T/server/.vm/system/etc/ld.so.preload"
DIRECT=0
SECOND_PORT=
start
check "T3 Code installs in an older system on kernels before 6.6" wait_for 180 "T3 Code is ready"
# shellcheck disable=SC2016
UNPACK='cd "$(mktemp -d)" && mkdir -m 777 d && tar -cf a.tar d && rmdir d && tar -xf a.tar && [ "$(stat -c %a d)" = 777 ]'
try "tar sets folder permissions there" 30 "$UNPACK"
try "the permission helper is loaded" 30 'grep -q t3vm-chmod /proc/self/maps'
check "SSH uses the main port without direct access" timeout 60 ssh -p 25565 "${SSH_OPTIONS[@]}" root@127.0.0.1 true
for name in postgres redis mariadb; do installed "$name" 120 running; done
try "databases keep their data" 60 'psql -h 127.0.0.1 -U postgres -tc "select 1 from kept" && [ "$(redis-cli get kept)" = yes ] && mariadb -h 127.0.0.1 -u root -e "use kept"'
try "installed packages persist" 30 'dpkg -s cowsay >/dev/null'
stop

echo; [ "$fails" = 0 ] && echo "All passed." || { logs; echo "$fails failed."; exit 1; }
