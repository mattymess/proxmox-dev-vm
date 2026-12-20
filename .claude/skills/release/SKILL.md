---
name: release
description: Publish a versioned release of proxmox-dev-vm - pick the next version number, write concise release notes, tag main and create the GitHub release that install.sh downloads. Use this whenever the user wants to release, ship, publish, cut, or tag a version ("release a patch", "cut v1.2.0", "publish a minor release", "make a new release"), or asks what changed since the last release or what the next version should be, even if they don't say "release notes".
---

# Releasing proxmox-dev-vm

A release here is what strangers get: `install.sh` downloads the newest published GitHub release (via `github.com/<repo>/releases/latest`) and builds a VM from it. Treat publishing as shipping to users, not as bookkeeping. That is why the steps below verify before tagging and ask before anything goes public.

Repo: `mattymess/proxmox-dev-vm`, default branch `main`. Tags are `vMAJOR.MINOR.PATCH`.

## 1. Check that main is releasable

- On `main`, working tree clean, and in sync with `origin/main`. If local commits are unpushed, show them and ask before pushing; the release must point at a commit that is on GitHub.
- CI green on the exact commit you will tag: `gh run list --branch main --limit 3 --json headSha,status,conclusion`. If it is still running, wait for it (`gh run watch`). Don't release a red or untested commit.
- Find the previous release: `gh release list --limit 1` (or `git describe --tags --abbrev=0`). No release yet means this is the first one.

## 2. Gather what changed

```sh
git log --no-merges --format='%h %s%n%b' <last-tag>..HEAD
git diff --stat <last-tag>..HEAD
```

Read commit bodies, not just subjects, and look at the diff where a subject is vague. You need to understand the effect on someone installing or running the VM, which commit messages often don't state directly.

If nothing user-facing changed (only CI, README wording, comments), say so and suggest skipping the release: the README on GitHub always shows `main`, so docs-only changes reach people without one.

## 3. Choose the version

Propose a number with a one-line reason, and let the user confirm or override.

- **Major** - something people rely on changed or disappeared, so they must do something differently. In this project: renamed or removed `create-vm.sh` / `install.sh` settings (`CI_USER`, `ALLOWED_CIDRS`, `PDV_VERSION`...), a changed default user, install path or Ubuntu release, a removed or renamed `dev-*` helper, stricter firewall defaults that can cut off existing access.
- **Minor** - new features, settings or helpers; existing usage keeps working.
- **Patch** - fixes only, nothing new to learn.
- First release: `v1.0.0` unless the user wants otherwise.

When a change sits between two levels, pick the higher one and say why. Under-calling a breaking change is the costly mistake.

## 4. Verify on a fresh VM

The release becomes what `install.sh` hands out, so it should have built a working VM since the last change to `create-vm.sh`, `cloud-init.yaml`, `provision.sh`, `bin/` or `share/`. Ask whether the user has done that. If not, offer to do it, and get a yes first because it creates a VM on their Proxmox host:

1. On the host, check out the exact commit in a temporary clone and run `VM_ID=<unused id> ./create-vm.sh`.
2. On the VM: `cloud-init status --wait` reports `done`, `dev-doctor` shows the runtimes, `sudo ufw status` is active.
3. Destroy it: `qm destroy <id> --purge`. Leave existing VMs alone.

Docs-only or CI-only releases can skip this. If the user declines, mention it in your final summary.

## 5. Write the release notes

Readers are people deciding whether to install or update. They want to know, in under a minute, what is different for them. Describe effects ("Pick your SSH key from the host instead of pasting it"), not implementation ("refactor pick_host_keys"). Group related commits into one bullet; many commits often make one change.

Use this structure, dropping any section that would be empty:

```markdown
<One or two sentences: the main point of this release.>

### Highlights
- <the 1-3 changes most people will care about>

### Added
### Changed
### Fixed
### Removed

### Upgrading
<Only if existing users must act, or there is a breaking change. Say exactly what to do.>

**Full changelog:** https://github.com/mattymess/proxmox-dev-vm/compare/<last-tag>...<new-tag>
```

Guidelines:

- **Concise.** Aim for about 5-12 bullets in total, one line each. A small patch may be just the summary sentence and two Fixed bullets. If notes grow long, you are listing commits instead of changes; merge them.
- **Leave out** CI, lint, refactors, typo fixes and README-only edits, unless they change what users see or do.
- **Always call out** breaking changes (also in Upgrading), security fixes (say what was exposed, briefly), changed defaults, new requirements (Proxmox or Ubuntu version, host changes such as storage settings), and anything the host or network side must change.
- **Upgrading existing VMs:** new releases only affect VMs created afterwards. If the change matters for existing VMs, tell people how to apply it: get the new version onto the VM and run its `./provision.sh` once (see the README's Updating section), plus any follow-up like re-running `dev-init`.
- **Known issues:** include a short section if something is known to be broken or limited in this release.
- **First release:** skip Added/Changed/Fixed. Write a short overview of what the project does and the main features, plus the install one-liner from the README.
- **Contributors:** if someone other than the maintainer authored commits, thank them. Write a GitHub `@handle` only when it is their real login (it notifies them); otherwise use their name.
- **Style:** plain language, sentence case, no marketing words, no em dash characters (use a plain hyphen), no emoji. Don't edit or create `CHANGELOG.md`; the GitHub release is the changelog.

## 6. Get approval, then publish

Show the user the version, the commit it will tag, and the full notes. Publishing is public and people may install it within minutes, so wait for an explicit yes.

```sh
git tag -a vX.Y.Z -m "vX.Y.Z" <commit>
git push origin vX.Y.Z
gh release create vX.Y.Z --verify-tag --title "vX.Y.Z" --notes-file <notes.md>
```

Write the notes to a temporary file and pass it with `--notes-file`, so Markdown and quotes survive intact.

## 7. Confirm it is live

- `gh release view vX.Y.Z` shows the notes.
- `install.sh` will pick it up: `curl -fsSLo /dev/null -w '%{url_effective}\n' https://github.com/mattymess/proxmox-dev-vm/releases/latest` ends in `/tag/vX.Y.Z`.
- CI on the tag passed, if it ran.

Then report the release URL and anything skipped (for example, the fresh-VM check).

## If something is wrong after publishing

Never move or reuse a published tag: people may already have installed that version, and a changed tag makes "v1.2.0" mean two different things. Publish a fix as the next patch instead. Deleting a release (`gh release delete vX.Y.Z --cleanup-tag`) is only for a release that was published by mistake moments ago, and only with the user's go-ahead.
