#!/bin/bash
set -u
IMAGE="$1"
T="$(mktemp -d)"
NAME="t3vm-smoke-$$"
OUT="$T/console"
fails=0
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
    --security-opt no-new-privileges --memory 3g --cpus 2 --pids-limit 2048 \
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
check "first start becomes ready" wait_for 1200 "T3 Code is ready"
[ "$fails" = 0 ] || exit 1
check "prints a pairing link" wait_for 60 "http://127.0.0.1:25565/pair#token="
check "T3 Code answers on the server's port" curl -fsS -o /dev/null http://127.0.0.1:25565/.well-known/t3/environment
vm 'echo "user=$(id -u) cores=$(nproc) mem=$(free -m | awk "/^Mem/ {print \$2}")"'
check "VM is root and sees its own limits" wait_for 30 "user=0 cores=2 mem=3072"
# shellcheck disable=SC2016
vm 'for i in $(seq 60); do [ -s /run/t3vm/disk ] && break; sleep 1; done; echo "disk=$(df -k --output=size / | tail -n 1 | xargs)"'
check "VM sees its own disk limit" wait_for 90 "^disk=20971520"
vm 'grep -q diskspace "/proc/$(cat /run/t3vm/pid)/maps" && echo t3-disk-works'
check "T3 Code reports that limit too" wait_for 30 "^t3-disk-works"
vm '[ "$(stat -c %d:%i /proc/pressure/cpu)" = "$(stat -c %d:%i /sys/fs/cgroup/cpu.pressure)" ] && echo own-pressure'
check "VM sees its own CPU pressure" wait_for 30 "^own-pressure"
for command in claude codex opencode agy kiro-cli pi muse fx; do
  vm "$command --version </dev/null >/dev/null && echo $command-works"
  check "$command runs" wait_for 60 "^$command-works"
done
check "SSH login finds t3" ssh_vm 'bash -lc "command -v t3"'
check "T3 Code's SSH mode would reuse the server" ssh_vm "bash -lc '$OWNER_CHECK'"
# shellcheck disable=SC2016
FULL_ACCESS='HOME=$(mktemp -d) claude --dangerously-skip-permissions -p hi </dev/null 2>&1 | grep -q "Not logged in" && echo full-access-works'
check "Claude Code allows full access as root" ssh_vm "bash -lc '$FULL_ACCESS'"
check "SFTP works" bash -c 'echo "ls projects" | timeout 60 sftp -P 25566 "$@" root@127.0.0.1 >/dev/null' _ "${SSH_OPTIONS[@]}"
check "SSH refuses logins without a key" password_refused
vm 'sudo apt-get update -qq && sudo apt-get install -y -qq cowsay >/dev/null && dpkg -s cowsay | grep Status && echo apt-works'
check "apt installs packages" wait_for 240 "^apt-works"
vm 'cd ~/projects && git init -q demo && cd demo && echo hi > file && git add . && git -c user.name=t -c user.email=t@t commit -qm x && echo git-works'
check "git works in projects" wait_for 60 "^git-works"
check "project files belong to the server's user" test "$(stat -c %u "$T/server/projects/demo/file")" = 988
echo 'vm install postgres redis mariadb' >&9
for name in postgres redis mariadb; do wait_for 600 "$name is running"; done
vm 'sleep 5; psql -h 127.0.0.1 -U postgres -c "create table kept(x int)" && redis-cli set kept yes && mariadb -h 127.0.0.1 -u root -e "create database kept" && echo databases-work'
check "databases install and answer" wait_for 600 "^databases-work"
vm 'vm install go rust bun java php && go version && cargo --version && bun --version && javac --version && composer --version && echo languages-work'
check "languages install" wait_for 900 "^languages-work"
wait_for 900 "browser is installed"
vm 'echo "<h1>hi</h1>" > /tmp/page.html && chromium --headless --screenshot=/tmp/page.png file:///tmp/page.html && file /tmp/page.png | grep -q PNG && echo browser-works'
check "the browser takes a screenshot" wait_for 120 "^browser-works"
echo github >&9
check "GitHub sign-in shows a code" wait_for 30 "GitHub sign-in code: [A-Z0-9]{4}-[A-Z0-9]{4}"
check "GitHub sign-in shows where to enter it" wait_for 30 "https://github.com/login/device"
stop; check "stops cleanly" test "$CODE" = 0

DIRECT=0
SECOND_PORT=
start
wait_for 180 "T3 Code is ready"
check "SSH uses the main port without direct access" timeout 60 ssh -p 25565 "${SSH_OPTIONS[@]}" root@127.0.0.1 true
wait_for 120 "mariadb is running"
vm 'psql -h 127.0.0.1 -U postgres -tc "select 1 from kept" && [ "$(redis-cli get kept)" = yes ] && mariadb -h 127.0.0.1 -u root -e "use kept" && echo data-kept'
check "databases keep their data" wait_for 60 "^data-kept"
vm 'dpkg -s cowsay >/dev/null && echo still-installed'; check "installed packages persist" wait_for 30 "^still-installed"
stop

echo; [ "$fails" = 0 ] && echo "All passed." || { echo "$fails failed."; exit 1; }
