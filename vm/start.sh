#!/bin/bash
set -u

HOME_DIR="${T3VM_HOME:-/home/container}"
DIST="${T3VM_DIST:-/opt/t3vm}"
CGROUP="${T3VM_CGROUP:-/sys/fs/cgroup}"
VM="$HOME_DIR/.vm"
SYSTEM="$VM/system"
LOG="$VM/t3.log"
RUN="$(mktemp -d /tmp/t3vm.XXXXXX)" || exit 1
T3_JOB=""
T3_LAUNCHER=""
SSH_JOB=""
DISK_JOB=""
DISK_NEXT=0
CLEAN_NEXT="${T3VM_CLEAN_AFTER:-600}"
SETUP=""
SETUP_AGAIN=0
ACCESS=()
NEW_KEY=""
INTRO_JOB=""
GITHUB_JOB=""

umask 022
say() { printf '[vm] %s\n' "$*"; }
die() { say "ERROR: $*"; rm -rf -- "${RUN:?}"; exit 1; }
on() { case "${1:-}" in 1|true|yes|on) return 0 ;; *) return 1 ;; esac; }

read_number() {
  local n=""
  [ -r "$1" ] && read -r n < "$1"
  case "$n" in ''|*[!0-9]*) return 1 ;; *) echo "$n" ;; esac
}

detect_limits() {
  local bytes quota="" period="" host_kb
  host_kb="$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)"
  if bytes="$(read_number "$CGROUP/memory.max" || read_number "$CGROUP/memory/memory.limit_in_bytes")"; then
    MEM_KB=$((bytes / 1024))
  else
    MEM_KB=$((${SERVER_MEMORY:-0} * 1024))
  fi
  LIMITED=1
  if [ "$MEM_KB" -le 0 ] || [ "$MEM_KB" -ge "$host_kb" ]; then MEM_KB="$host_kb"; LIMITED=0; fi

  CPUS="$(nproc)"
  if [ -r "$CGROUP/cpu.max" ]; then
    read -r quota period < "$CGROUP/cpu.max"
  else
    quota="$(read_number "$CGROUP/cpu/cpu.cfs_quota_us")"
    period="$(read_number "$CGROUP/cpu/cpu.cfs_period_us")"
  fi
  if [[ "$quota" =~ ^[0-9]+$ && "$period" =~ ^[1-9][0-9]*$ ]]; then
    quota=$(((quota + period - 1) / period))
    [ "$quota" -ge "$CPUS" ] || CPUS="$quota"
  fi

  DISK_KB="$(sed -n 's/^disk_mb *= *"\{0,1\}\([0-9]\{1,12\}\).*/\1/p' "$HOME_DIR/.vm-limits.properties" 2>/dev/null | head -n 1)"
  DISK_KB=$((10#${DISK_KB:-0} * 1024))

  PIDS="$(read_number "$CGROUP/pids.max" || read_number "$CGROUP/pids/pids.max" || echo unlimited)"
}

memory_used_kb() {
  local used cache
  used="$(read_number "$CGROUP/memory.current" || read_number "$CGROUP/memory/memory.usage_in_bytes" || echo 0)"
  cache="$(cat "$CGROUP/memory.stat" "$CGROUP/memory/memory.stat" 2>/dev/null \
    | awk '$1 == "inactive_file" || $1 == "total_inactive_file" {n = $2} END {printf "%.0f", n}')"
  used=$(((used - ${cache:-0}) / 1024))
  if [ "$used" -ge 0 ]; then echo "$used"; else echo 0; fi
}

write_meminfo() {
  local free=$((MEM_KB - $(memory_used_kb)))
  [ "$free" -ge 0 ] || free=0
  printf '%-16s%8d kB\n' MemTotal: "$MEM_KB" MemFree: "$free" MemAvailable: "$free" \
    Buffers: 0 Cached: 0 SwapCached: 0 SwapTotal: 0 SwapFree: 0 Shmem: 0 SReclaimable: 0 > "$RUN/meminfo"
}

write_disk() { printf '%s %s\n' "$DISK_KB" "$1" > "$RUN/disk.new" && mv "$RUN/disk.new" "$RUN/disk"; }

scan_disk() {
  local used
  used="$(nice -n 19 du -sk "$HOME_DIR" 2>/dev/null | cut -f1)"
  [[ "$used" =~ ^[0-9]+$ ]] && [ -d "$RUN" ] || return
  write_disk "$used"
  echo "$used" > "$VM/disk-used"
}

update_disk() {
  local used
  [ "$DISK_KB" -gt 0 ] || return 0
  if [ -n "$DISK_JOB" ]; then
    kill -0 "$DISK_JOB" 2>/dev/null && return
    DISK_JOB=""
    DISK_NEXT=$((SECONDS + 300))
  fi
  [ "$SECONDS" -ge "$DISK_NEXT" ] || return 0
  if [ ! -e "$RUN/disk" ] && used="$(read_number "$VM/disk-used")"; then write_disk "$used"; fi
  scan_disk </dev/null &
  DISK_JOB=$!
}

clean_daily() {
  [ "$ready" = 1 ] && [ "$SECONDS" -ge "$CLEAN_NEXT" ] || return 0
  CLEAN_NEXT=$((SECONDS + 86400))
  in_vm nice -n 19 /opt/t3vm/vm clean auto </dev/null &
}

unpack_system() {
  [ -f "$SYSTEM/.t3vm-ready" ] && return 0
  say "Setting up the Linux system. This happens once and takes a minute or two..."
  rm -rf -- "${VM:?}/system.new" "${VM:?}/system"
  mkdir -p "$VM/system.new" || return 1
  local result
  zstd -dc "$DIST/system.tar.zst" | tar -xf - -C "$VM/system.new" --no-same-owner
  result="${PIPESTATUS[*]}"
  [ "$result" = "0 0" ] || return 1
  touch "$VM/system.new/.t3vm-ready" && mv "$VM/system.new" "$SYSTEM"
}

update_helpers() {
  local preload="$SYSTEM/etc/ld.so.preload" helper=/usr/local/lib/t3vm-chmod.so
  tar -xf "$DIST/helpers.tar" -C "$SYSTEM" --no-same-owner || return 1
  rm -f -- "$SYSTEM/etc/apt/apt.conf.d/docker-clean"
  grep -qsxF "$helper" "$preload" || echo "$helper" >> "$preload"
}

keep_mount_points() {
  mkdir -p "$SYSTEM/opt/t3vm" "$SYSTEM/run/t3vm" && touch "$SYSTEM"/opt/t3vm/{provision.sh,vm,clean.py,agent-note.md}
}

prepare() {
  mkdir -p "$HOME_DIR/projects" "$VM/home/projects" || return 1
  chmod 700 "$VM"
  unpack_system || return 1
  update_helpers || return 1
  keep_mount_points || return 1
  if [ ! -e "$VM/home/.bashrc" ]; then
    cp "$SYSTEM/etc/skel/.bashrc" "$SYSTEM/etc/skel/.profile" "$VM/home/" 2>/dev/null
  fi
  rm -rf -- "${VM:?}/tmp"
  mkdir -p "$VM/tmp" && chmod 1777 "$VM/tmp"
}

chosen_agents() {
  local agent switch
  for agent in claude codex opencode antigravity kiro pi muse fx; do
    switch="INSTALL_${agent^^}"
    if on "${!switch:-0}"; then printf '%s ' "$agent"; fi
  done
}

in_vm() {
  local limits=() android=()
  [ ! -d "$VM/home/android-sdk" ] || android=(ANDROID_HOME=/root/android-sdk)
  [ "$LIMITED" = 0 ] || limits=(-b "$RUN/meminfo:/proc/meminfo")
  if cat "$CGROUP/cpu.pressure" >/dev/null 2>&1; then limits+=(-b "$CGROUP/cpu.pressure:/proc/pressure/cpu"); fi
  env -i --default-signal=INT,QUIT PROOT_TMP_DIR="$RUN" ${PROOT_NO_SECCOMP:+PROOT_NO_SECCOMP="$PROOT_NO_SECCOMP"} \
    HOME=/root USER=root LOGNAME=root SHELL=/bin/bash TERM="${TERM:-xterm-256color}" \
    LANG=en_US.UTF-8 TZ="${TZ:-UTC}" \
    PATH=/root/.local/bin:/root/.cargo/bin:/root/.bun/bin:/root/go/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    NPM_CONFIG_PREFIX=/root/.local \
    OMP_NUM_THREADS="$CPUS" \
    IS_SANDBOX=1 "${android[@]}" \
    T3CODE_HOME=/root/.t3 T3CODE_NO_BROWSER=1 T3CODE_SERVER_BROWSER_SANDBOX=0 \
    T3CODE_ENVIRONMENT_LABEL="${VM_NAME:-T3 VM}" T3CODE_ENVIRONMENT_MACHINE_KIND=cloud \
    T3_VERSION="${T3_VERSION:-latest}" AGENTS="$(chosen_agents)" \
    "${T3VM_PROOT:-/usr/local/bin/proot}" -r "$SYSTEM" -i "${VM_ID:-0:0}" -w /root/projects --kill-on-exit \
      -b /dev -b /proc -b /sys "${limits[@]}" \
      -b /etc/resolv.conf -b /etc/hosts -b /etc/hostname \
      -b "$VM/tmp:/tmp" -b "$VM/home:/root" -b "$HOME_DIR/projects:/root/projects" \
      -b "$DIST/provision.sh:/opt/t3vm/provision.sh" -b "$DIST/vm:/opt/t3vm/vm" -b "$DIST/clean.py:/opt/t3vm/clean.py" -b "$DIST/agent-note.md:/opt/t3vm/agent-note.md" -b "$RUN:/run/t3vm" \
      "$@"
}

interruptible() { "$@" </dev/null & wait "$!"; }

PORT="${SERVER_PORT:-3773}"
PANEL_DIRECT="${DIRECT_ACCESS:-0}"
PANEL_URL="${PUBLIC_URL:-}"
PANEL_SSH_KEY="${SSH_KEY:-}"
PANEL_SSH_PORT="${SSH_PORT:-}"

saved() { sed -n "s/^$1=//p" "$VM/settings" 2>/dev/null | head -n 1; }

save() {
  { grep -v "^$1=" "$VM/settings" 2>/dev/null; printf '%s=%s\n' "$1" "$2"; } > "$VM/settings.new" \
    && mv "$VM/settings.new" "$VM/settings"
}

load_settings() {
  DIRECT_ACCESS="$PANEL_DIRECT"
  on "$DIRECT_ACCESS" || DIRECT_ACCESS="$(saved DIRECT_ACCESS)"
  PUBLIC_URL="${PANEL_URL:-$(saved PUBLIC_URL)}"
  SSH_KEY="${PANEL_SSH_KEY:-$(saved SSH_KEY)}"
  SSH_PORT="${PANEL_SSH_PORT:-$(saved SSH_PORT)}"
  if on "$DIRECT_ACCESS"; then
    BIND=0.0.0.0
    T3_PORT="$PORT"
    SSH_LISTEN="$SSH_PORT"
  else
    BIND=127.0.0.1
    T3_PORT=3773
    [ "$PORT" != 3773 ] || T3_PORT=3774
    SSH_LISTEN="${SSH_PORT:-$PORT}"
  fi
  URL="${PUBLIC_URL:-http://${SERVER_IP:-127.0.0.1}:$PORT}"
}

t3_launcher() { cat "$VM/home/.local/bin/t3" 2>/dev/null; }

start_t3() {
  T3_LAUNCHER="$(t3_launcher)"
  : > "$LOG"
  chmod 600 "$LOG"
  # shellcheck disable=SC2016
  in_vm /bin/sh -c 'echo $$ > /run/t3vm/pid
    export LD_PRELOAD=/usr/local/lib/t3vm-diskspace.so; exec t3 serve --host "$1" --port "$2"' sh "$BIND" "$T3_PORT" \
    </dev/null >>"$LOG" 2>&1 &
  T3_JOB=$!
}

signal_vm() {
  local pid=""
  [ -r "$RUN/$2" ] && read -r pid < "$RUN/$2"
  [ -z "$pid" ] || kill "-$1" "$pid" 2>/dev/null
}

stop_vm() {
  trap '' INT TERM
  local i
  say "Stopping..."
  signal_vm TERM ssh-pid
  [ -z "$DISK_JOB" ] || kill "$DISK_JOB" 2>/dev/null
  stop_services
  if [ -n "$T3_JOB" ]; then
    signal_vm TERM pid
    for ((i = 0; i < 40; i++)); do
      kill -0 "$T3_JOB" 2>/dev/null || break
      sleep 0.5
    done
    if kill -0 "$T3_JOB" 2>/dev/null; then signal_vm KILL pid; fi
  fi
  rm -rf -- "${RUN:?}"
  say "Stopped."
  exit 0
}

start_services() {
  local extra=()
  if on "${INSTALL_BROWSER:-0}"; then extra=(browser); fi
  in_vm /opt/t3vm/vm boot "${extra[@]}" </dev/null &
}

serve_requests() {
  local file name id
  for file in "$RUN"/request-*; do
    [ -e "$file" ] || continue
    name="${file##*/request-}"
    rm -f -- "$file"
    id=0:0
    [ "$name" != postgres ] || id="$(awk -F: '$1 == "postgres" {print $3 ":" $4}' "$SYSTEM/etc/passwd")"
    case "$name" in postgres|redis|mariadb) VM_ID="$id" in_vm /opt/t3vm/vm serve "$name" </dev/null & ;; esac
  done
}

restart_t3() {
  local i old_listen="$SSH_LISTEN"
  say "Restarting T3 Code..."
  signal_vm TERM pid
  for ((i = 0; i < 40; i++)); do kill -0 "$T3_JOB" 2>/dev/null || break; sleep 0.5; done
  if kill -0 "$T3_JOB" 2>/dev/null; then signal_vm KILL pid; fi
  wait "$T3_JOB" 2>/dev/null
  load_settings
  [ "$SSH_LISTEN" = "$old_listen" ] || stop_ssh
  start_t3
  [ "$SSH_LISTEN" = "$old_listen" ] || start_ssh
  ready=0
  started=$SECONDS
}

restart_if_updated() {
  local launcher
  [ "$ready" = 1 ] || return 0
  launcher="$(t3_launcher)"
  [ -n "$launcher" ] && [ "$launcher" != "$T3_LAUNCHER" ] || return 0
  say "T3 Code was updated."
  case "${T3_VERSION:-latest}" in
    latest|stable|nightly) ;;
    *) say "WARNING: the Startup tab still says version $T3_VERSION, which the next server start installs again. Change it there." ;;
  esac
  restart_t3
}

stop_services() {
  local file pid signal i
  for file in "$RUN"/service-*; do
    if [ -r "$file" ] && read -r pid signal < "$file"; then kill "-$signal" "$pid" 2>/dev/null; fi
  done
  for file in "$RUN"/service-*; do
    if ! [ -r "$file" ] || ! read -r pid _ < "$file"; then continue; fi
    for ((i = 0; i < 30; i++)); do kill -0 "$pid" 2>/dev/null || break; sleep 0.5; done
  done
}

healthy() { curl -fsS -m 3 -o /dev/null "http://127.0.0.1:$T3_PORT/.well-known/t3/environment" 2>/dev/null; }

valid_key() {
  local key_pattern='^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-(ssh-ed25519|ecdsa-sha2-nistp256)@openssh\.com) [A-Za-z0-9+/]+=*( .*)?$'
  [[ "$1" =~ $key_pattern ]]
}

valid_ssh_port() { [[ "$1" =~ ^[1-9][0-9]{3,4}$ ]] && [ "$1" -le 65535 ] && [ "$1" != "$T3_PORT" ]; }

stop_ssh() {
  [ -n "$SSH_JOB" ] || return 0
  signal_vm TERM ssh-pid
  wait "$SSH_JOB" 2>/dev/null
  SSH_JOB=""
}

start_ssh() {
  local keys="$VM/home/.ssh/authorized_keys" kept type blob
  [ -n "${SSH_KEY:-}${SSH_PORT:-}" ] || return 0
  if [ -z "${SSH_KEY:-}" ]; then
    say "SSH is off: it needs an SSH public key."
    return 0
  fi
  if ! valid_key "$SSH_KEY"; then
    say "SSH is off: the SSH key must be one public key, such as 'ssh-ed25519 AAAA...'."
    return 0
  fi
  if ! valid_ssh_port "$SSH_LISTEN"; then
    say "SSH is off: T3 Code uses port $T3_PORT, so SSH needs another port assigned to this server."
    return 0
  fi

  mkdir -p "$VM/home/.ssh" "$VM/home/.t3vm" && chmod 700 "$VM/home/.ssh" "$VM/home/.t3vm"
  read -r type blob _ <<<"$SSH_KEY"
  kept="$(grep -v ' t3vm-panel$' "$keys" 2>/dev/null)"
  printf '%s\n' ${kept:+"$kept"} "$type $blob t3vm-panel" > "$keys"
  chmod 600 "$keys"
  if [ ! -s "$VM/home/.t3vm/ssh_host_key" ]; then
    interruptible in_vm dropbearkey -t ed25519 -f /root/.t3vm/ssh_host_key >/dev/null 2>&1
  fi

  : > "$VM/ssh.log"
  # shellcheck disable=SC2016
  in_vm /bin/sh -c 'echo $$ > /run/t3vm/ssh-pid
    exec dropbear -F -E -e -s -m -r /root/.t3vm/ssh_host_key -P /run/t3vm/dropbear-pid -p "$1"' sh "$SSH_LISTEN" \
    </dev/null >>"$VM/ssh.log" 2>&1 &
  SSH_JOB=$!
}

show_ssh() {
  local host="${URL#*://}"
  host="${host%%[:/]*}"
  if [ -z "$SSH_JOB" ]; then say "SSH is off. Type 'setup', or set an SSH key in the Startup tab."; return; fi
  say "SSH: ssh -p $SSH_LISTEN root@$host"
  say "SSH host key: $(in_vm dropbearkey -y -f /root/.t3vm/ssh_host_key </dev/null 2>/dev/null | sed -n 's/^Fingerprint: *//p')"
}

t3_json() { in_vm t3 "$@" --json </dev/null 2>/dev/null | sed -n '/^{/,$p'; }

show_request() {
  say "Waiting for you to approve this machine:"
  say "  1. Open T3 Code on a device signed in as $(jq -r '.for // "your account"' <<<"$1")"
  say "  2. Open the account menu, then T3 Connect"
  say "  3. Check that the code is $(jq -r '.code // "?"' <<<"$1") and approve this machine"
}

connect_to() {
  local email="$1" out json
  if ! [[ "$email" =~ ^[^[:space:]@-][^[:space:]@]*@[^[:space:]@]+\.[^[:space:]@]+$ ]]; then
    say "'$email' is not an email address."
    return 1
  fi
  if ! out="$(in_vm t3 connect --for "$email" --json </dev/null 2>&1)"; then
    say "The T3 Connect request failed:"
    tail -n 5 <<<"$out"
    return 1
  fi
  json="$(sed -n '/^{/,$p' <<<"$out")"
  if [ "$(jq -r '.status // empty' <<<"$json" 2>/dev/null)" = already_linked ]; then
    say "This machine is already on T3 Connect."
    return 0
  fi
  printf '%s\n' "$email" > "$VM/connect-email"
  show_request "$json"
}

auto_connect() {
  local request status last=""
  if t3_json status | jq -e '.connect.enabled' >/dev/null 2>&1; then
    say "This machine is on T3 Connect."
    return
  fi
  if [ -z "${T3_EMAIL:-}" ]; then
    [ -n "$SETUP" ] || on "${DIRECT_ACCESS:-0}" || [ -n "$SSH_JOB" ] || say "Type 'connect you@example.com' with your T3 account's email to use this machine."
    return
  fi
  [ -r "$VM/connect-email" ] && read -r last < "$VM/connect-email"
  if [ "$last" = "$T3_EMAIL" ]; then
    request="$(t3_json connect request status)"
    status="$(jq -r '.status // empty' <<<"$request" 2>/dev/null)"
    case "$status" in
      pending) show_request "$request"; return ;;
      approved) say "Approved. This machine is joining T3 Connect."; return ;;
      rejected|cancelled) say "The T3 Connect request was $status. Type 'connect $T3_EMAIL' to ask again."; return ;;
    esac
  fi
  connect_to "$T3_EMAIL"
}

pair() {
  local link
  if ! on "${DIRECT_ACCESS:-0}"; then
    say "Direct access is off. Use 'connect', 'setup', or turn on Direct Access in the Startup tab."
    return
  fi
  link="$(t3_json auth pairing create --base-url "$URL" --ttl 15m --label "Panel console" | jq -r '.pairUrl // empty')"
  [ -n "$link" ] || { say "Could not create a pairing link."; return; }
  say "Pair a device (works once, within 15 minutes): $link"
  case "$URL" in https://*) ;; *) say "This link uses plain HTTP. Only use it over a network or VPN you trust." ;; esac
}

github_user() { sed -n 's/^ *user: *//p' "$VM/home/.config/gh/hosts.yml" 2>/dev/null | head -n 1; }

show_status() {
  local used file pid services="" user
  for file in "$RUN"/service-*; do
    if [ -r "$file" ] && read -r pid _ < "$file" && kill -0 "$pid" 2>/dev/null; then services+="${file##*service-} "; fi
  done
  user="$(github_user)"
  if healthy; then say "T3 Code:   running"; else say "T3 Code:   not answering"; fi
  say "Memory:    $(($(memory_used_kb) / 1024)) of $((MEM_KB / 1024)) MB"
  say "CPU:       $CPUS core(s)"
  if [ -r "$RUN/disk" ]; then
    read -r _ used < "$RUN/disk"
    say "Disk:      $((used / 1024)) of $((DISK_KB / 1024)) MB"
  fi
  say "Processes: $(read_number "$CGROUP/pids.current" || read_number "$CGROUP/pids/pids.current" || echo '?') of $PIDS"
  say "Databases: ${services:-none running}"
  say "GitHub:    ${user:-not signed in}"
  in_vm t3 connect status </dev/null 2>/dev/null
}

setup_ask() {
  case "$SETUP" in
    access)
      say "SETUP - How do you want to reach this machine from T3 Code?"
      say "  connect   T3 Connect: works anywhere, no open port (recommended)"
      say "  ssh       SSH: needs your public key"
      say "  direct    Direct access: opens port $PORT, without encryption of its own"
      say "Type one or more, separated by spaces or commas, or 'skip'." ;;
    email)
      say "SETUP - T3 Connect: type the email of your T3 account, or 'skip'." ;;
    ssh-key)
      say "SETUP - SSH: paste your public key, such as 'ssh-ed25519 AAAA...', or 'skip'."
      say "Never paste a private key. The key's owner gets full access to this machine." ;;
    ssh-port)
      say "SETUP - SSH: direct access uses port $PORT, so SSH needs a second one."
      say "Assign it to this server under Network and type it here, or 'skip'." ;;
    url)
      say "SETUP - Direct access: type the HTTPS address that leads to port $PORT, such as https://vm.example.com."
      say "Type 'default' for http://${SERVER_IP:-127.0.0.1}:$PORT, only for a network or VPN you trust, or 'skip'." ;;
    github)
      say "SETUP - GitHub: lets agents use every repository your account can."
      say "Type 'yes' to sign in with a one-time code, or 'skip'." ;;
    github-wait) say "SETUP - Waiting for GitHub. Enter the code there, or type 'skip' to move on." ;;
    tools)
      say "SETUP - Extras: postgres redis mariadb bun go rust java php"
      say "Type the names to install, separated by spaces or commas, or 'skip'." ;;
  esac
}

setup_finish() {
  SETUP=""
  : > "$VM/setup-done"
  say "Setup is finished. Type 'setup' to go through it again, or 'help' for all commands."
}

setup_next() {
  case "$SETUP" in
    start)
      if [ "$SETUP_AGAIN" = 1 ]; then
        SETUP=access
      elif [ -n "${T3_EMAIL:-}" ] || on "$DIRECT_ACCESS" || [ -n "$SSH_JOB" ] \
        || t3_json status | jq -e '.connect.enabled' >/dev/null 2>&1; then
        SETUP=github
      else
        SETUP=access
      fi ;;
    access|email|ssh-key|ssh-port|url|restart)
      SETUP="${ACCESS[0]:-github}"
      ACCESS=("${ACCESS[@]:1}") ;;
    github|github-wait) SETUP=tools ;;
    tools) setup_finish; return ;;
  esac
  if [ "$SETUP" = github ] && [ -n "$(github_user)" ]; then SETUP=tools; fi
  setup_ask
}

setup_ssh() {
  save SSH_KEY "$NEW_KEY"
  save SSH_PORT "$1"
  stop_ssh
  load_settings
  if [ "$SSH_KEY" != "$NEW_KEY" ]; then
    say "The SSH key in the Startup tab is used instead. Clear it there to use yours."
  fi
  start_ssh
  show_ssh
  setup_next
}

setup_answer() {
  local answer="$1" words word chosen=""
  case "$answer" in
    'skip all') setup_finish; return ;;
    skip|no|n)
      [ "$SETUP" != github-wait ] || say "Moving on. You can still enter the code until it expires."
      setup_next
      return ;;
  esac
  read -ra words <<<"${answer//,/ }"
  case "$SETUP" in
    access)
      for word in "${words[@]}"; do
        case "$word" in connect|ssh|direct) chosen+=" $word " ;; *) return 1 ;; esac
      done
      ACCESS=()
      case "$chosen" in *' direct '*) ACCESS+=(url) ;; esac
      case "$chosen" in *' ssh '*) ACCESS+=(ssh-key) ;; esac
      case "$chosen" in *' connect '*) ACCESS+=(email) ;; esac
      setup_next ;;
    email)
      if interruptible connect_to "$answer"; then setup_next; else setup_ask; fi ;;
    ssh-key)
      if valid_key "$answer"; then
        NEW_KEY="$answer"
        if on "$DIRECT_ACCESS" && [ -z "$PANEL_SSH_PORT" ]; then SETUP=ssh-port; else setup_ssh ""; return; fi
      else
        say "That is not one public key."
      fi
      setup_ask ;;
    ssh-port)
      if ! valid_ssh_port "$answer"; then
        say "That is not a second port. T3 Code uses port $T3_PORT."
        setup_ask
        return
      fi
      setup_ssh "$answer" ;;
    url)
      if [ "$answer" = default ]; then
        answer=""
      elif ! [[ "$answer" =~ ^https?://[^[:space:]]+$ ]]; then
        say "That is not an address."
        setup_ask
        return
      fi
      save PUBLIC_URL "${answer%/}"
      save DIRECT_ACCESS 1
      if valid_key "$SSH_KEY" && [ -z "$SSH_PORT" ] && [ "${ACCESS[0]:-}" != ssh-key ]; then
        NEW_KEY="$SSH_KEY"
        ACCESS=(ssh-port "${ACCESS[@]}")
      fi
      SETUP=restart
      restart_t3 ;;
    github)
      case "$answer" in
        yes|y)
          in_vm /opt/t3vm/vm github </dev/null &
          GITHUB_JOB=$!
          SETUP=github-wait ;;
        *) return 1 ;;
      esac ;;
    tools)
      interruptible in_vm /opt/t3vm/vm known "${words[@]}" || return 1
      in_vm /opt/t3vm/vm install "${words[@]}" </dev/null &
      setup_next ;;
    *) return 1 ;;
  esac
}

turn_off_ssh() {
  if [ -n "$PANEL_SSH_KEY" ]; then
    say "SSH is set in the Startup tab. Clear the key there and restart the server."
    return
  fi
  save SSH_KEY ""
  save SSH_PORT ""
  stop_ssh
  load_settings
  say "SSH is off."
}

turn_off_direct() {
  if on "$PANEL_DIRECT"; then
    say "Direct access is set in the Startup tab. Set it to 0 there and restart the server."
  elif ! on "$DIRECT_ACCESS"; then
    say "Direct access is already off."
  else
    save DIRECT_ACCESS 0
    save PUBLIC_URL ""
    restart_t3
    say "Direct access is off."
  fi
}

setup_tick() {
  case "$SETUP" in
    start|restart) [ "$ready" = 0 ] || kill -0 "$INTRO_JOB" 2>/dev/null || setup_next ;;
    github-wait) kill -0 "$GITHUB_JOB" 2>/dev/null || setup_next ;;
  esac
}

show_help() {
  cat <<'HELP'
[vm] Setup and connection
  setup              Go through the guided setup again
  connect <email>    Add this machine to a T3 account
  ssh                Show the SSH address and host key
  ssh off            Turn off SSH that was set up here
  pair               Show a one-time link for direct access
  direct off         Turn off direct access that was set up here
  github             Sign in to GitHub with a one-time code

[vm] Databases, languages and browser
  vm list            Show what is available, installed and running
  vm install <name>  Install one or more, for example: vm install postgres bun
  vm start <name>    Start a database now and on every start
  vm stop <name>     Stop a database and keep it off

[vm] Machine
  vm clean           Remove abandoned temporary files (also runs daily)
  vm clean --dry-run Only show what that would remove
  update [version]   Update T3 Code and restart it, which interrupts running agents
  status             Show health, usage, databases and connection
  stats [days]       Show T3 Code activity, token use and cost, for example: stats 7
  logs               Show the last T3 Code log lines
  run <command>      Run any command, for example: run apt-get update
  stop               Stop the server
  help               Show this list
HELP
  [ -z "$SETUP" ] || setup_ask
}

handle() {
  local command="${1%$'\r'}" rest="" words
  case "$command" in *' '*) rest="${command#* }"; command="${command%% *}" ;; esac
  case "$SETUP:$command" in
    email:connect) setup_answer "$rest"; return ;;
    access:connect) [ "$rest" = "${rest#*@}" ] && setup_answer "$command${rest:+ $rest}" && return ;;
    access:ssh|access:direct) [ "$rest" != off ] && setup_answer "$command${rest:+ $rest}" && return ;;
    github:github) setup_answer yes; return ;;
  esac
  case "${command//\'/}" in
    t3|*/t3) case "$rest" in update|update\ *) command=update; rest="${rest#update}"; rest="${rest//\'/}" ;; esac ;;
  esac
  case "$command" in
    '') ;;
    help) show_help ;;
    setup)
      ACCESS=()
      SETUP=start
      SETUP_AGAIN=1 ;;
    connect) if [ -n "$rest" ]; then connect_to "$rest" & else say "Usage: connect you@example.com"; fi ;;
    pair) pair & ;;
    ssh) if [ "$rest" = off ]; then turn_off_ssh; else show_ssh & fi ;;
    direct) if [ "$rest" = off ]; then turn_off_direct; else say "Type 'setup' to turn on direct access, or 'direct off'."; fi ;;
    vm)
      read -ra words <<<"${rest//,/ }"
      in_vm /opt/t3vm/vm "${words[@]}" </dev/null & ;;
    github) in_vm /opt/t3vm/vm github </dev/null & ;;
    update)
      read -ra words <<<"$rest"
      in_vm /opt/t3vm/vm update "${words[@]}" </dev/null & ;;
    status) show_status & ;;
    stats)
      read -ra words <<<"$rest"
      in_vm /opt/t3vm/vm stats "${words[@]}" </dev/null & ;;
    logs) tail -n 40 "$LOG" ;;
    run) if [ -n "$rest" ]; then in_vm /bin/bash -c "$rest" </dev/null & else say "Usage: run <command>"; fi ;;
    stop) stop_vm ;;
    *)
      if [ -n "$SETUP" ] && setup_answer "$command${rest:+ $rest}"; then return; fi
      say "Unknown command '$command'. Type 'help'."
      setup_ask ;;
  esac
}

trap stop_vm INT TERM
detect_limits
write_meminfo
[ -z "${T3VM_BUILD:-}" ] || say "Image version: ${T3VM_BUILD::7}"
say "This VM has $((MEM_KB / 1024)) MB of memory and $CPUS CPU core(s)."
[ "$MEM_KB" -ge 2000000 ] || say "WARNING: agents need at least 2 GB of memory and may be killed below that."
if [ "$PIDS" != unlimited ] && [ "$PIDS" -lt 1024 ]; then
  say "WARNING: only $PIDS processes are allowed. Ask the admin to raise container_pid_limit on this node."
fi

interruptible prepare || die "Could not set up the Linux system. Check the server's disk limit (15 GB or more)."
interruptible in_vm /bin/bash /opt/t3vm/provision.sh || die "Setup failed."
load_settings
update_disk
start_t3
start_ssh
start_services

ready=0
started=$SECONDS
while :; do
  read -r -t 2 line
  result=$?
  if [ "$result" -eq 0 ]; then
    handle "$line"
  elif [ "$result" -le 128 ]; then
    sleep 2
  fi

  if ! kill -0 "$T3_JOB" 2>/dev/null; then
    tail -n 20 "$LOG"
    stop_services
      signal_vm TERM ssh-pid
    die "T3 Code stopped unexpectedly."
  fi
  if [ -n "$SSH_JOB" ] && ! kill -0 "$SSH_JOB" 2>/dev/null; then
    SSH_JOB=""
    say "SSH stopped. T3 Code keeps running. Is port $SSH_LISTEN assigned to this server? Last output:"
    tail -n 3 "$VM/ssh.log"
  fi
  if [ "$ready" = 0 ]; then
    if healthy; then
      ready=1
      if [ -z "$SETUP" ] && [ ! -e "$VM/setup-done" ]; then SETUP=start; fi
      say "T3 Code is ready. Type 'help' for commands."
      { auto_connect; if on "${DIRECT_ACCESS:-0}"; then pair; fi; [ -z "$SSH_JOB" ] || show_ssh; } &
      INTRO_JOB=$!
    elif [ $((SECONDS - started)) -gt 300 ]; then
      tail -n 20 "$LOG"
      die "T3 Code did not start within 5 minutes."
    fi
  fi
  [ "$LIMITED" = 0 ] || write_meminfo
  update_disk
  restart_if_updated
  clean_daily
  serve_requests
  setup_tick
  [ "$(stat -c %s "$LOG" 2>/dev/null || echo 0)" -lt 20000000 ] || : > "$LOG"
done
