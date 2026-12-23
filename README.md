# headless-t3code-egg

A Pterodactyl and Calagopus egg that gives each user a Linux machine for AI coding agents, controlled from [T3 Code](https://t3.codes).

It comes with Ubuntu 24.04, Node.js, Python, Git and the agents you choose. Its a normal container, so nodes need no privileged mode or KVM. Inspired by [Pterodactyl-VPS-Egg](https://github.com/ysdragon/Pterodactyl-VPS-Egg).

## For users

1. Create the server, switch on the agents you want and start it.
2. Follow the setup in the console. `skip` passes a step.
3. In T3 Code, open **Settings → Providers**, turn on your agents and sign in.

Type `help` in the console for all commands, or `setup` to go through the setup again.

### Ways to connect

| Method | Port | Notes |
| --- | --- | --- |
| **T3 Connect** | None | Approve the machine in T3 Code under account menu → **T3 Connect** |
| **SSH** | Main port | Public key only, user `root`. Add it in T3 Code under **Settings → Environments** |
| **Direct access** | Main port | Plain HTTP: put it behind HTTPS or a VPN |

SSH and direct access together need a second port, assigned under Network.

### Databases, languages and browser

You and your agents can install these at any time:

```bash
vm list
vm install postgres bun
```

Available: `postgres`, `redis`, `mariadb`, `bun`, `go`, `rust`, `java`, `php`, `browser`. Databases start with the VM, need no password and are only reachable inside it.

### Cleanup

Agents leave a lot behind. Once a day the VM removes what nothing will use or create again:

- Entries in `/tmp` unused for 3 days, and in `/var/tmp` for 30 days
- Claude Code versions older than the current one
- Downloaded `.deb` packages and interrupted npm downloads

It keeps anything a running process uses, Git repositories, your projects, chats, databases, and caches such as npm, `node_modules` and browsers, which would only be downloaded again.

`vm clean --dry-run` shows what would go, `vm clean` removes it now and `vm clean off` stops the daily run. The last list is in `/root/.t3vm/clean.log`.

### Stats

`stats` in the console, or `vm stats` in the VM, shows activity, token use and cost from the T3 Code database: totals, per model, per project and per day. `stats 7` covers the last 7 days including today, `stats 1` only today.

Costs are estimates at API prices, not what a subscription bills. They use T3 Code's price list, including custom prices and model aliases from its settings. If that list is missing or older than a day, `stats` downloads it from [LiteLLM](https://github.com/BerriAI/litellm), where T3 Code gets it too.

### Limits

- No Docker, `systemd` or ports below 1024.
- File-heavy work such as `npm install` is slower than on a real VM.
- Agents have no sandbox of their own.

## Development

```bash
tests/unit.sh                  # logic only, no Docker
docker build -t headless-t3code-egg:test .
tests/smoke.sh headless-t3code-egg:test       # the real image
```

GitHub Actions runs these and publishes the image from `main`. Make the package public after the first publish. Forks must change the image name in the egg, where it appears twice.
