# proxmox-dev-vm

Scripted, repeatable Ubuntu 26.04 LTS remote development VM for Proxmox VE, built for **Node.js**, **Bun**, **AI coding agents** (Claude Code, OpenAI Codex, Gemini CLI), **Orca / Herdr** SSH workflows, **Tailscale**, and **Caddy** wildcard HTTPS via a DNS challenge (Cloudflare by default, [other providers](#using-another-dns-provider) supported).

## Features
- **Nothing fetched from this repo at runtime:** `create-vm.sh` embeds `provision.sh` and all helpers into the VM's cloud-init data from your local checkout. What you read is exactly what runs.
- **Security hardened:** SSH keys only (no passwords, no root login), `ufw` allowing only SSH `22` and HTTPS `443` from networks you choose plus Tailscale, Docker published ports bound to `127.0.0.1`, `fail2ban`, and unattended OS security patches.
- **No surprise updates:** apart from Ubuntu security patches, nothing updates on a schedule. Run `dev-update` when you want newer tools.
- **Per-project tool versions:** [mise](https://mise.jdx.dev) gives each project the Node.js, Bun or other tool versions it pins, with current defaults everywhere else. See [Project tool versions](#project-tool-versions).
- **zsh, your way:** the [Starship](https://starship.rs) prompt, autosuggestions, syntax highlighting, zoxide and common git aliases by default, or a bare shell. See [Shell](#shell).
- **Orca, Herdr & agent ready:** the environment is set in `~/.zshenv` with mise shims on `PATH`, so non-interactive SSH sessions and AI agents get each project's tool versions too. A global Git hook copies `.env*` files into newly created worktrees, while still running each repo's own hooks.
- **Reach dev servers your way:** SSH port forwarding (`http://localhost:5173`), `tailscale serve`, or Caddy HTTPS subdomains (`https://app.dev.example.com`) with no router ports opened. See [Accessing dev servers](#accessing-dev-servers).
- **Built-in CLI helpers:**
  - `dev-init` - interactive setup for Git, GitHub CLI, Caddy HTTPS, firewall, Tailscale, AI agent logins, and optional global `AGENTS.md` import
  - `dev-route` - add, list, or remove HTTPS reverse proxy routes (`dev-route add app 3000`)
  - `dev-firewall` - show or change which networks can reach SSH/HTTPS
  - `dev-agent-sync` - per-project helper that symlinks `CLAUDE.md` and `GEMINI.md` to `AGENTS.md`
  - `dev-update` - updates OS packages, Caddy, the global mise tools, Claude Code, and a URL-imported `AGENTS.md`
  - `dev-doctor` - health check for runtimes, firewall, SSL, Docker binding, pending reboots, and logins

## Quick start (on the Proxmox host)
Requires Proxmox VE 7.2 or newer. Clone this repository on the host and run as root:

    ./create-vm.sh

It prompts for the SSH public key you will log in with. Find yours with `ls ~/.ssh/*.pub` on your own computer (usually `id_ed25519.pub` or `id_rsa.pub`; never the file without `.pub`). On a Mac, copy it with `pbcopy < ~/.ssh/id_ed25519.pub` and paste. No key yet? Create one with `ssh-keygen -t ed25519`.

The script downloads the Ubuntu cloud image (cached in `/var/cache/proxmox-dev-vm` and re-downloaded only when Ubuntu publishes a new build), verifies its SHA-256 checksum, creates the VM (set to start automatically when the host boots), and starts it.

### Optional overrides
    VM_ID=110 VM_NAME=ubuntu-dev-box STORAGE=local-lvm BRIDGE=vmbr0 \
    MEMORY=16384 CORES=6 DISK_SIZE=120G \
    SSH_KEY_FILE=/path/to/laptop.pub \
    ALLOWED_CIDRS=192.168.10.0/24,10.6.0.0/24 \
    ./create-vm.sh

For networking, the script asks for an optional static IP. Press Enter for DHCP (then add a DHCP reservation on your router), or type an address outside your router's DHCP range, e.g. `192.168.1.50/24`. The gateway defaults to the Proxmox host's gateway and DNS to the host's DNS servers. To skip the prompt, set `IP_CIDR` (or `IP_CIDR=dhcp`), plus optionally `GATEWAY` and `NAMESERVER="1.1.1.1 9.9.9.9"`. The script refuses an address that already answers on the network. When it finishes, it prints the VM's IP and the `ssh` command.

`STORAGE` is detected automatically when unset (it prefers `local-lvm`, then `local-zfs`, then any active storage that accepts VM disks). The script checks the storage and bridge before downloading anything.

## Post-boot setup (inside the VM)
If you used DHCP, give the VM a DHCP reservation on your router so its LAN IP never changes. Then SSH in as `dev@<vm-ip>` (or add the [`~/.ssh/config` block](#1-ssh-port-forwarding) first and use `ssh dev-vm`), wait for provisioning with `cloud-init status --wait`, and run:

    dev-init

## Firewall
By default SSH and HTTPS accept connections from any private network (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`) and from Tailscale. Every other inbound port is blocked.

Narrow it to just the networks you connect from, either with `ALLOWED_CIDRS` at creation time, in `dev-init`, or any time later:

    dev-firewall set 192.168.10.0/24,10.6.0.0/24

The VM does not need to live on your VPN subnet. The firewall only looks at the source address of each connection, so list your workstation VLAN plus your VPN's client subnet. To see the address the VM sees for you, run `echo $SSH_CONNECTION` while connected (the first field). `dev-firewall` refuses changes that would lock out your current SSH session.

## Accessing dev servers
Run your dev server on the VM as usual (`bun dev`, `npm run dev`). Its port is not reachable from other machines, so pick one of these ways to open it:

1. **[SSH port forwarding](#1-ssh-port-forwarding):** `http://localhost:5173` on your laptop, exactly like local development. Paste a block into `~/.ssh/config` once; nothing to set up on the VM.
2. **[Tailscale](#2-tailscale-share-one-app):** one app at a time at `https://<vm-name>.<tailnet>.ts.net`, from any device on your tailnet, including phones.
3. **[Caddy with your domain](#3-caddy-https-subdomains-with-your-domain):** any number of apps at `https://app.dev.example.com`, from your LAN, VPN or tailnet.

Dev servers can keep listening on `localhost` (their default) for all three; no `--host` flag or firewall change is needed.

### 1. SSH port forwarding
Add this to `~/.ssh/config` on your laptop, with the VM's IP or Tailscale name:

```
Host dev-vm
  HostName 192.168.x.x
  User dev
  # Common dev server ports (Next.js, Astro, Vite, Angular, Django, ...)
  LocalForward 3000 localhost:3000
  LocalForward 4321 localhost:4321
  LocalForward 5173 localhost:5173
  LocalForward 4200 localhost:4200
  LocalForward 8000 localhost:8000
  LocalForward 8080 localhost:8080
  # Share one connection, so extra sessions don't try to forward the ports again
  ControlMaster auto
  ControlPath ~/.ssh/cm-%C
  ControlPersist 10m
```

Then connect with `ssh dev-vm` (or from your editor or Orca using that host), start the dev server, and open `http://localhost:5173`. The ports stay forwarded while you are connected and for 10 minutes after. The browser treats `localhost` as a secure origin, so service workers, secure cookies and clipboard APIs work as they do locally.

- For another port, add a `LocalForward` line. VS Code and Cursor Remote-SSH also forward new ports automatically when a server starts.
- A forwarded port can't be used by a dev server running on your laptop at the same time; whichever starts first gets it.

### 2. Tailscale: share one app
Tailscale can serve one app at a time at the VM's tailnet name, with a real HTTPS certificate and no port in the URL:

    sudo tailscale serve --bg 5173      # https://<vm-name>.<tailnet>.ts.net -> localhost:5173
    tailscale serve status
    sudo tailscale serve --https=443 off

One-time setup: in the Tailscale admin console, enable **MagicDNS** and **HTTPS Certificates** under **DNS**. The first request after enabling can take a little while as the certificate is issued. The URL works from any device on your tailnet and nowhere else, and needs no firewall changes. To switch apps, run the command again with the other port.

Add Vite's allowed host for the tailnet name: `server: { allowedHosts: ['.ts.net'] }` (see [Vite and host names](#vite-and-host-names)).

For several apps at once, add a domain: re-run `dev-init` and use `dev-route`. Caddy needs port 443, so `dev-init` offers to turn this share off first.

Avoid `tailscale serve --https=<port>` with the same port number your app uses. On Linux, Tailscale then holds that port on its own address, and apps that listen on all interfaces (Next.js dev, Express's `app.listen(port)`) fail with `EADDRINUSE` on their next restart.

### 3. Caddy: HTTPS subdomains with your domain
Caddy is optional and set up by `dev-init`. Pick a dev domain such as `dev.example.com`, with its DNS on Cloudflare (or [another provider](#using-another-dns-provider)), and point it at the VM. Use either record or both:

1. **Local / router DNS (e.g. Firewalla custom DNS), for your LAN and VPN:** point `*.dev.example.com` to the VM's reserved LAN IP (`192.168.x.x`). VPN clients only see this record if your VPN client config uses the router as its DNS server.
2. **Public DNS at your provider, for Tailscale** (on Cloudflare, set the proxy OFF / DNS-only): add a wildcard `A` record for `*.dev` pointing to the VM's Tailscale IP (`100.x.y.z`). This works anywhere you are on your tailnet. The address is only reachable from your tailnet, so publishing it is low risk.

Caddy obtains a single wildcard certificate through your DNS provider's API, so no ports need to be open to the internet. For Cloudflare, `dev-init` asks for an API token with **Zone > Zone > Read** and **Zone > DNS > Edit** permissions, limited to that one zone.

Then add a route per app:

    dev-route add app 5173      # https://app.dev.example.com -> localhost:5173
    dev-route list
    dev-route rm app

#### Using another DNS provider
Caddy has plugins for many DNS providers, including Route 53, Google Cloud DNS, DigitalOcean, Porkbun, Namecheap and Hetzner (see [caddy-dns](https://github.com/caddy-dns)). The provider is set in one file, `share/caddy-dns.sh`. For example, for AWS Route 53:

```sh
DNS_PROVIDER_NAME="AWS Route 53"
CADDY_DNS_PLUGIN="github.com/caddy-dns/route53"
CADDY_DNS_DIRECTIVE='dns route53'
DNS_CREDENTIAL_VARS=(AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_REGION)
DNS_CREDENTIAL_HELP="Create an IAM user limited to your hosted zone (policy: github.com/caddy-dns/route53) and an access key for it."
```

The plugin's README lists its Caddyfile settings and the credentials it needs. In a fork, change the file before creating VMs. On an existing VM, run the changed copy's `./provision.sh` (it rebuilds Caddy with the new plugin), then `dev-init`.

### Vite and host names
Vite rejects requests for host names other than `localhost` and IP addresses, so add your dev domain (and `.ts.net` if you use `tailscale serve`) to `vite.config.ts`. SSH forwarding needs nothing, since the browser uses `localhost`:

```ts
export default defineConfig({
  server: { allowedHosts: ['.dev.example.com', '.ts.net'] },
})
```

### Docker
Published ports (`-p 3000:3000`, Compose `ports:`) bind to `127.0.0.1` only, because Docker's own firewall rules would otherwise bypass `ufw` and expose them to your whole network. Reach them like any other dev server, with one of the three options above.

## Project tool versions
[mise](https://mise.jdx.dev) reads a project's `mise.toml`, and also `.nvmrc`, `.node-version` and `devEngines.runtime` in `package.json`, so repos set up for nvm or fnm work as they are. It does not read `engines.node`, which it treats as a compatibility range, not a version to develop with. A version a project asks for installs on first use.

Outside any project, the global `~/.config/mise/config.toml` applies: Node.js LTS, Bun, Corepack (`pnpm`, `yarn`), Codex, Gemini CLI, Starship and zoxide. Change a version there (`mise use -g node@24`) and `dev-update` keeps it.

Every mise config under `~/projects` is trusted (mise's `trusted_config_paths`), so a cloned repo's `mise.toml` can set environment variables and run hooks as soon as you or an agent `cd` into it. Elsewhere, a `mise.toml` that only pins tools works right away, but one that can run code or change the environment (such as `[env]`) must be trusted first: a mise command you type in a terminal in the project trusts it, or run `mise trust`. Until then, agents and other non-interactive shells there fail with a "not trusted" error.

## Shell
zsh is the login shell, with history, completion and fzf key bindings (Ctrl-R history, Ctrl-T files, Alt-C directories). By default it also has:

- the [Starship](https://starship.rs) prompt
- autosuggestions and syntax highlighting
- [zoxide](https://github.com/ajeetdsouza/zoxide): `z foo` jumps to the most used directory matching `foo`
- common git aliases from Oh My Zsh: `g`, `ga`, `gb`, `gc`, `gcm`, `gco`, `gd`, `gl`, `glg`, `gp`, `gst`

For a bare shell, add either or both of these to `~/.zshenv`, below the proxmox-dev-vm block:

    DEV_VM_PROMPT=plain     # built-in user@host path (branch) prompt instead of Starship
    DEV_VM_ZSH_PLUGINS=0    # no autosuggestions, syntax highlighting, zoxide or git aliases

Starship's stock prompt draws icons from a [Nerd Font](https://www.nerdfonts.com), so install one in the terminal you connect from (nothing is needed on the VM). It uses `share/starship.toml` until you create `~/.config/starship.toml` (for example `scp ~/.config/starship.toml dev-vm:~/.config/`).

Shell defaults live in `share/shell/` and are sourced from a small block at the top of `~/.zshenv`, `~/.zshrc` and `~/.bashrc`, so your own lines and dotfiles below it are kept. In a fork, change the defaults in `share/shell/zshrc` and `share/starship.toml`.

## Updating
- **Tools:** run `dev-update`. It re-runs the installed `/opt/proxmox-dev-vm/provision.sh`, which is idempotent. Claude Code's background auto-updater is disabled so it also only updates here. Update mise-managed tools with `dev-update` or `mise upgrade`, not their own self-updaters (such as `bun upgrade`).
- **Kernel/OS security patches** install automatically but take effect only after a reboot. Ubuntu's login banner and `dev-doctor` show when one is pending; reboot when convenient with `sudo reboot`.
- **These scripts:** get a newer copy of this repo onto the VM (for example `git clone` or `git pull`), review the changes, and run its `./provision.sh` once. It installs itself into `/opt/proxmox-dev-vm`.

## Security notes
- The `dev` user has passwordless `sudo` and is in the `docker` group, so anything running as `dev`, including AI agents, effectively has root on the VM. Consider putting the VM on its own network segment and blocking it from reaching the rest of your LAN (especially the Proxmox web UI).
- AI agents can use any credential on the VM: your `gh` login, SSH keys, cloud tokens. Use fine-grained, narrowly scoped tokens.
- Cloning a repo into `~/projects` trusts its mise config, so its `mise.toml` can run code when you `cd` into it. Clone repos you have not reviewed somewhere else.
- If you import a global `AGENTS.md` from a URL, whoever controls that URL controls your agents' instructions on every `dev-update`.
- Downloads are verified as far as upstream allows. The Ubuntu image is checked against Ubuntu's published SHA-256 list. Tailscale and mise install from their signed apt repos (mise's key comes via Debian's curated extrepo list). mise checks Node.js against Node's signed `SHASUMS256.txt`, Bun against Bun's published checksums, and Starship and zoxide against the checksums and signatures their aqua registry entries declare; npm packages (Codex, Gemini CLI, Corepack) get npm's Sigstore provenance check when the package publishes one. Caddy custom builds and Claude Code come from each project's official HTTPS endpoint (Caddy's build server publishes no checksums; Claude Code uses its official install script).

## License
[MIT](LICENSE)
