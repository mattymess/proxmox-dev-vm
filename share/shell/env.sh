# shellcheck shell=sh
# Environment for every shell, including non-interactive SSH commands
# (`ssh dev-vm node -v`, Orca/Herdr, AI agents). Sourced from ~/.zshenv and
# the top of ~/.bashrc by provision.sh.

# Claude Code updates only via `dev-update`, never in the background.
export DISABLE_AUTOUPDATER=1

# mise shims run the tool version the current directory asks for (mise.toml,
# .nvmrc, .node-version, package.json devEngines), so node, bun, pnpm and the
# agent CLIs resolve per project even without `mise activate`. Interactive
# shells add `mise activate` on top. ~/.bun/bin holds `bun add -g` commands.
case ":$PATH:" in
  *":$HOME/.local/share/mise/shims:"*) ;;
  *) export PATH="$HOME/.local/share/mise/shims:$HOME/.local/bin:$PATH:$HOME/.bun/bin" ;;
esac
