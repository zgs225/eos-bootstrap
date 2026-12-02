# AGENTS.md

## What this repo is

- `bootstrap.sh` chains: pacman (git/base-devel/ansible) → AUR (`paru`) → `ansible-playbook` → `chezmoi` → `chezmoi init --apply` (or `chezmoi update --init`). The `--init` flag on the `update` branch regenerates `~/.config/chezmoi/chezmoi.toml` from the dotfiles repo's `.chezmoi.<format>.tmpl` before applying, so re-running bootstrap picks up edits to that template. When `dotfiles_use_encryption: true`, it checks for an age identity at `~/.config/chezmoi/key.txt` (or `$AGE_KEY_FILE`) before invoking chezmoi and `die`s if missing. See `README.md` for the overview and `docs/runbook.md` for day-to-day edits.

## Two-repo model (load-bearing)

- **This repo** owns the *coarse* system layer: packages, systemd services, kernel tunables, NetworkManager connection profiles, user groups, sudoers, polkit.
- **Dotfiles repo** (separate, URL in `ansible/group_vars/all.yml::dotfiles_repo`, branch in `dotfiles_branch`) owns the *fine* user layer: `~/.config/**`, i3/polybar/rofi/dunst/picom configs, GTK themes, and `~/.config/mise/config.toml`.

Boundary rule — do not violate:
- Ansible never writes under `~`.
- `chezmoi` never installs packages or enables services.
- `bootstrap.sh` is the only place both sides are coordinated.

## Layout (entry points)

- `bootstrap.sh` — top-level entry; resolves `dotfiles_repo` / `dotfiles_branch` / `dotfiles_use_encryption` by **grepping `ansible/group_vars/all.yml`** (not via `ansible-inventory`). Keep those grep patterns stable.
- `ansible/playbook.yml` — single playbook, `hosts: localhost`, `become: true`. Role order is significant: `packages → fonts → mise → docker → earlyoom → services → network → kernel → logging → power → fingerprint → user → display`.
- `ansible/group_vars/all.yml` — the only place to set per-machine identity: `target_user`, `user_groups`, `optional_services`, `vm_services`, `dotfiles_repo`, `dotfiles_branch`, `dotfiles_use_encryption`.
- `ansible/roles/services/vars/core_services.yml` — hardcoded, code-review required. `optional_services` (in `group_vars`) is the free-form list.
- `ansible/roles/packages/defaults/main.yml` — package lists: `pacman_packages`, `packages_pacman_absent` (actively removed; e.g. pacman `go`, which mise owns), `thunar_packages`, `vm_pacman_packages` (VM-only, auto-detected), `aur_packages`. Deliberately in `defaults/`, not `vars/`: Ansible only auto-loads `vars/main.yml` from a role, not sibling files. AUR is installed via `paru` with `become_user: target_user` and `PARU=1`; requires `paru` to already be on PATH (installed by `bootstrap.sh` step 2, not by Ansible).
- `ansible/roles/network/files/nmconnection/*.nmconnection` — drop-in: any file here is `copy`-deployed to `/etc/NetworkManager/system-connections/` as `root:root 0600` and triggers a NetworkManager reload. `.gitkeep` is intentionally excluded by the glob.
- `ansible/roles/user/files/polkit/{*.rules,*.pkla}` — same drop-in pattern to `/etc/polkit-1/rules.d/`.
- `ansible/roles/fonts/` — installs `inter-font` (extra) and deploys `/etc/fonts/local.conf`, the generic-family stacks (`sans-serif` → Inter/Noto Sans CJK SC/DejaVu Sans; `serif` → Source Han Serif CN/Noto Serif CJK SC/DejaVu Serif; `monospace` → JetBrains Mono/JetBrainsMono Nerd Font/LXGW WenKai Mono/DejaVu Sans Mono). The load position is load-bearing: `conf.d/51-local.conf` includes `local.conf` at position **51**, before `60-latin.conf` — the same `<prefer>` lists in a `conf.d/6x-*.conf` (or a prefix-less `conf.d/local.conf`) silently lose to the distro lists. User overrides in `~/.config/fontconfig/fonts.conf` (loaded at 50 via `50-user.conf`) still win. Windows/Office family names are untouched — those stay with the packages role's `59-ms-cjk-alias.conf`. Apply with `--tags fonts`.
- `ansible/roles/kernel/templates/sysctl.d.conf.j2` — sysctl tunables (file-max, inotify, swappiness, BBR). Handler `Apply sysctl` runs `sysctl --system`.
- `ansible/roles/kernel/defaults/main.yml::kernel_modules` — append module names here; rendered to `/etc/modules-load.d/eos.conf`.
- `ansible/roles/kernel/tasks/tmpdir.yml` — keeps `/tmp` on disk: masks `tmp.mount` (Arch enables the upstream tmpfs default via `local-fs.target.wants/tmp.mount`), strips a `tmpfs /tmp` line from `/etc/fstab`, and deploys `/etc/tmpfiles.d/tmp.conf`. That file **replaces** `/usr/lib/tmpfiles.d/tmp.conf` wholesale, so the vendor's age-based rules are restated in the template (`D /tmp … 10d`, `D /var/tmp … 30d`) — dropping them silently would leave `/tmp` with boot-time clearing only. `D!` clears `/tmp` at boot (the `!` makes it `--boot`-only, so the daily `systemd-tmpfiles --clean` never empties a running `/tmp`). All three tasks apply on the **next boot** — the running tmpfs mount is never unmounted, because in-flight `/tmp` sockets and lockfiles would break.
- `ansible/roles/logging/` — journald retention drop-in (`SystemMaxUse`/`MaxRetentionSec`/`Compress` via `templates/journald.conf.j2`, one-shot `journalctl --vacuum-size` to shrink existing journals to the cap), global logrotate `compress`, generic logrotate rules for unmanaged text logs (`templates/logrotate-eos.conf.j2` → `/etc/logrotate.d/eos`: Xorg, xrdp, installer relics), one-shot gzip of pre-existing uncompressed rotated logs, and `logrotate.timer` enablement. Tune via `defaults/main.yml` (`logging_journald_system_max_use_mb` etc.).
- `ansible/roles/docker/` — renders `docker_daemon_config` (`defaults/main.yml`) to `/etc/docker/daemon.json` as JSON, so dockerd CLI flags can be added as keys (current: `insecure-registries` for the plain-HTTP registry). A `dockerd --validate --config-file` task runs **after** the template and **before** the handler, so a bad edit fails the play while docker is still running on its previous config. The role sits *before* `services` so the config exists on the first start of `docker.service`. Credentials are not managed here — `docker login` writes `~/.docker/config.json`, which is user-scoped (dotfiles boundary).
- `ansible/roles/earlyoom/` — renders `EARLYOOM_ARGS` into `/etc/default/earlyoom`; the unit comes from the `earlyoom` package and is enabled via `core_services`. Rules are comm-name lists in `defaults/main.yml` (`earlyoom_ignore_names` = never a victim, `earlyoom_avoid_names` = −300, `earlyoom_prefer_names` = +300; each is joined into one anchored ERE, because earlyoom keeps only the **last** regex per option). Matching is against `/proc/PID/comm`, i.e. the name truncated to 15 bytes — never the cmdline. `earlyoom_cli_args` is the single source of truth for both the env file and `tasks/verify.yml`, and holds no quotes on purpose: systemd splits `$EARLYOOM_ARGS` at whitespace without stripping quotes. `-s 100,100` disables the swap condition deliberately (upstream needs memory AND swap low; Ubuntu demoted `ManagedOOMSwap=kill` for the same reason). `tasks/verify.yml` runs the daemon with `--dryrun -m 99,99` on every play and fails if an ignored/avoided name is still selected, so an app rename cannot silently invalidate the lists. Rationale + 2026-12-02 OOM evidence: `docs/earlyoom.md`.
- `ansible/roles/packages/tasks/bluetooth.yml` — auto-detects bluetooth via `lspci -k` / `lsusb` and conditionally installs `bluez` + `bluez-utils` and enables `bluetooth.service`. No manual gate.
- `ansible/roles/packages/tasks/thunderbolt.yml` — auto-detects a Thunderbolt/USB4 controller via `lspci` and deploys `/etc/udev/rules.d/90-thunderbolt.rules` (auto-authorizes **any** router on `add` — generic dock hotplug, PCIe-tunneled NICs appear plug-and-play) plus a `/etc/modules-load.d/thunderbolt.conf` fragment. **No pacman package**: the `thunderbolt` module ships with the kernel. Do **not** install `bolt`/boltd — it would take over authorization and fight the udev rule. Assumes `security=user` with IOMMU DMA protection (the Intel default); this is a blanket authorize-all, so the only DMA containment is VT-d.
- `ansible/roles/packages/tasks/keyd.yml` + `ansible/roles/packages/templates/keyd/default.conf.j2` — system-wide keyd remapping (`/etc/keyd/default.conf`). `keyd.service` is enabled via `core_services`. Per-application overrides (`~/.config/keyd/app.conf`) and the i3 autostart line live in the dotfiles repo — boundary rule applies.
- `ansible/roles/display/tasks/autologin.yml` — creates a systemd drop-in at `/etc/systemd/system/getty@tty1.service.d/autologin.conf` to auto-login `target_user` on tty1 (VM autologin → startx → i3 chain). Defaults `display_autologin_tty: tty1`.
- `ansible/roles/display/tasks/touchpad.yml` + `templates/touchpad-natural-scroll.conf.j2` — deploys `/etc/X11/xorg.conf.d/40-touchpad-natural-scroll.conf`, an InputClass for all touchpads enabling: macOS-style natural scrolling (`Option "NaturalScrolling" "on"`), tap-to-click with lrm button map (`Tapping` + `TappingButtonMap` → two-finger tap = right click, three-finger = middle; gated by `display_touchpad_tap_click`, default `true`), and optionally clickfinger (`ClickMethod "clickfinger"` → two-finger physical press = right; gated by `display_touchpad_clickfinger`, default `false`). The whole drop-in is gated by `display_touchpad_natural_scroll` (default `true`); set `false` to remove it.

## Commands

```bash
# Full bootstrap (asks for sudo, idempotent end-to-end)
./bootstrap.sh

# Re-apply Ansible only
ansible-playbook ansible/playbook.yml --ask-become-pass

# Re-apply dotfiles only
chezmoi update --init

# Lint (ansible-lint, yamllint, shellcheck)
tests/lint.sh

# Idempotency check — runs playbook twice, fails if second run has changed=[1-9] in PLAY RECAP
tests/idempotency.sh
```

## Conventions

- Bash: `set -euo pipefail`; `log`/`die` helpers; colors via ANSI escapes.
- Ansible: localhost only, `forks=4`, `host_key_checking=False`, `pipelining=True` (`ansible/ansible.cfg`). `community.general >= 8.0.0` is required (`ansible/requirements.yml`).
- All roles tag tasks (e.g., `tags: [packages, pacman]`) so individual steps can be run with `--tags`. Role `tasks/main.yml` files fan out via dynamic `include_tasks`, which does **not** propagate tags to inner tasks — so each include block carries the tags twice: on the include statement and in `apply: { tags: [...] }`. New include-based roles must follow the same pattern or `--tags` will silently skip their inner tasks.
- The `aur` task uses `changed_when: false` and `check_mode: false` — its idempotency is enforced by `paru --needed`, not by Ansible's change detection.
- The `bluetooth` task uses `failed_when: rc not in [0, 1]` — detection must not error when hardware is absent.
- The `sudoers` drop validates with `visudo -cf %s` before writing.
- **Comments: add sparingly.** Code should be self-explanatory; only add a comment when it conveys non-obvious intent, constraints, or gotchas that the code cannot express. When needed, keep it to the minimum — no narrating what the code already says.

## Gotchas an agent would otherwise miss

- **`dotfiles_repo` must be set** in `ansible/group_vars/all.yml` before `./bootstrap.sh` runs; the script dies with `dotfiles_repo not set` otherwise. SSH URLs (e.g., `git@github.com:...`) are fine and are the default.
- **`dotfiles_use_encryption` requires a pre-placed age identity.** When `true`, `bootstrap.sh` checks for `~/.config/chezmoi/key.txt` (or `$AGE_KEY_FILE`) before invoking chezmoi. The `age` package is installed by the `packages` role. The encryption config (`[encryption.age] recipient`) lives in the dotfiles repo's `.chezmoi/chezmoi.toml`. Do not add identity-fetching logic to `bootstrap.sh` — key placement is manual by design.
- **VM guest packages are auto-detected, not always installed.** `vm_pacman_packages` (`cloud-init`, `qemu-guest-agent`, `spice-vdagent`) from `roles/packages/defaults/main.yml` install only when `is_vm` is true (`virtualization_role == 'guest'`) and are actively *removed* (plus their units disabled/stopped) on bare metal. On VM guests, the `vm_services` list in `group_vars/all.yml` then gates which of those units are enabled/started — set it to the standard Proxmox set (5 units) only on VM guests.
- **Mise tool versions live in the dotfiles repo**, not here. `ansible/roles/mise/tasks/main.yml` only installs the `mise` binary; `mise install` runs from a `run_once_after_*` script in the dotfiles repo.
- **`chezmoi update` alone does not regenerate `chezmoi.toml`.** The dotfiles repo's `.chezmoi.<format>.tmpl` is only re-rendered when `update --init` (or a fresh `init --apply`) runs. Plain `chezmoi update` does `git pull` + `apply` but leaves the existing config file untouched. `bootstrap.sh` uses `update --init` for that reason; if you ever invoke chezmoi by hand, prefer `chezmoi update --init` (or `chezmoi apply --init` after pulling) so template edits take effect.
- **First run is not 100% Ansible-managed**: `paru` is bootstrapped by bash (no Ansible module for building it). The guard `if ! command -v paru` keeps re-runs safe.
- **Single-machine scope is intentional.** No inventory generalization, no multi-host support — adding a second machine is explicitly out of scope per the design spec.
- **`tests/idempotency.sh` greps the PLAY RECAP** for `changed=[1-9]`, not the task list. New roles must not produce `changed=` tasks on a steady-state re-run; if a task is inherently non-idempotent, add a `creates:`/`removes:` guard or use `changed_when: false`.
- **A kernel upgrade without a reboot breaks all lazy module loading.** pacman deletes `/usr/lib/modules/<old-version>` immediately, so on the still-running old kernel any module not already in memory fails with `modprobe: FATAL: Module X not found` — the visible symptom is a USB stick that udisks2 refuses to mount ("kernel does not support exfat"), because it only consults `/proc/filesystems`. `kernel_modules` preloads `exfat` to keep removable media usable in that window; the real fix is still to reboot after every `linux` upgrade.
- **No firewall (`ufw`) is installed or configured** by design. Don't add it without a spec change.
- **`user_groups` is appended**, not replaced (`append: true` in `groups.yml`) — adding a new group won't drop existing memberships.
- The dotfiles repo is expected to be writable via the user's normal SSH key; the bootstrap script does not configure `~/.ssh/config` — that's the dotfiles repo's job.
- **Display chain needs dotfiles-repo coordination.** The `display` role installs Xorg packages, configures agetty autologin on tty1, and deploys the touchpad natural-scrolling Xorg drop-in. The rest of the chain is in the dotfiles repo: `~/.xinitrc` must exec i3, and `~/.zprofile` must conditionally run `startx` on tty1 (`[ -z "${DISPLAY}" ] && [ "${XDG_VTNR}" -eq 1 ] && exec startx`). These are user-level files, so they belong in chezmoi, not this repo.
- **Touchpad natural scrolling is an Xorg InputClass, not a runtime `xinput set-prop`.** The drop-in in `/etc/X11/xorg.conf.d/40-touchpad-natural-scroll.conf` is re-applied by Xorg on every device add, so it survives suspend/resume hotplug — the failure mode of the old dotfiles-repo `~/.config/i3/scripts/natural-scroll` (`exec_always` + `xinput set-prop`), which reset to the libinput default after the touchpad was re-enumerated and only re-ran on i3 reload. That i3 script and its `exec_always` line are now redundant and should be removed from the dotfiles repo. The drop-in only takes effect on the next X server start/login, not the running session.
- **Handler names must be unique across roles.** All roles run against localhost in a single play, so handlers share one namespace and `notify` matches by name globally. A `notify: Reload udev` in the packages role silently fires the *fingerprint* role's identically-named handler (last-defined wins), leaving your own handler as dead code — it only "worked" because both happened to run `udevadm control --reload-rules`. The thunderbolt handlers are therefore named `... for thunderbolt` to stay self-contained. Also: handlers execute in **definition** order, not notify order — the thunderbolt udev-reload handler is defined *before* its trigger handler so the trigger fires against freshly reloaded rules (get this backwards and the trigger runs against stale rules and authorizes nothing).
- **`keyd.service` requires `target_user` in the `keyd` group** to access `/run/keyd.socket` for `keyd-application-mapper`. The group is added via `user_groups` in `group_vars/all.yml`, but the new membership only takes effect after the user logs out and back in (or runs `newgrp keyd`). The mapper will silently fail to apply per-app overrides until then.
- **keyd config hot-reload uses `keyd reload`, not `systemctl reload`.** The upstream `keyd.service` has no `ExecReload=`, so `Reload keyd` handler invokes the binary's IPC reload subcommand. The handler accepts rc 0/1 to tolerate the rare "daemon not yet up" race on first deploy.
- **i3 `$mod = Alt` collides with app Alt-shortcuts.** Apps use Alt heavily (Alt+F4, Alt+Tab, Alt+Enter in Firefox menu accelerators, etc.). Because keyd rebinds Alt+c/v/x/a to Ctrl+c/v/x/a via the `alt` layer, expect to whitelist more apps in `~/.config/keyd/app.conf` over time. Check `~/.config/keyd/app.log` for the matched WM_CLASS strings.
- **libfprint upgrades wipe the fingerprint driver.** The FocalTech proprietary driver is deployed at `/usr/lib/libfprint-2.so.2.0.0`, a path owned by the `libfprint` package — every pacman upgrade of libfprint restores the stock library, losing the patchelf shim injection, and fprintd reports "No devices available". The pacman hook `/etc/pacman.d/hooks/focaltech-libfprint-restore.hook` (→ `/usr/local/sbin/focaltech-restore-driver`, both deployed by the fingerprint role) re-injects the driver PostTransaction. Manual fix if it ever regresses: run the restore script or `ansible-playbook ... --tags fingerprint`. Symptom check: `fprintd-list $USER` + `patchelf --print-needed /usr/lib/libfprint-2.so.2.0.0 | grep shim`.
- **polkit fingerprint PAM is a full drop-in, not lineinfile.** `/etc/pam.d/polkit-1` doesn't exist by default (factory config is `/usr/lib/pam.d/polkit-1`), so the fingerprint role deploys the complete file (pam_fprintd `sufficient` + system-auth fallthrough, same pattern as sudo). This is what makes fingerprint work in all polkit prompts — including Bitwarden's "Unlock with system authentication" (polkit action `com.bitwarden.Bitwarden.unlock`, policy auto-installed by Bitwarden on first enable). Bitwarden additionally requires a **polkit authentication agent** in the session (i3 has none by default): `polkit-gnome` is in `pacman_packages`, the autostart `exec` line lives in the dotfiles i3 config. Without the agent, enabling the feature in Bitwarden silently does nothing.
- **The `lizardbyte` pacman repo DB is fetched from github.com.** When github is unreachable, `pacman --sync --refresh` (run by the packages role's pacman task) fails on that one repo and aborts the whole play before later roles run. Workaround for urgent single packages: `pacman -S --needed <pkg>` (no refresh; the Arch mirrors' DBs usually sync fine), then re-run the playbook once github is reachable again.
- **Right-Alt loses AltGr semantics.** The keyd template explicitly rebinds `rightalt = layer(alt)` which overrides the upstream default of `layer(altgr)`. Right-Alt international character entry (e.g. `AltGr+E` for `€` on European layouts) no longer works. Acceptable because CJK input goes through fcitx5; if you switch to a European layout later, change the rightalt line to `layer(altgr)` in `default.conf.j2`.
- **`responsively-bin` only launches without arguments.** The packaged `/usr/bin/responsively` is the AppImage's `AppRun`, whose AppDir detection probes `-e "$path/$1"` and walks up to `/` when an argument is given, ending with `APPDIR=""` and `/responsivelyapp: No such file or directory`. So `responsively --version` always "fails" while a bare `responsively` starts fine (and the `.desktop` `Exec` passes no args, so menu/rofi launches work). Close the app from the UI; killing the wrapper's child is enough, the `atexit` re-exec only fires on normal exit.

## Proxy support

- When bootstrapping behind a restrictive network, set standard proxy env vars before running `./bootstrap.sh`:
  ```bash
  export HTTP_PROXY=http://10.0.0.1:7890
  export HTTPS_PROXY=http://10.0.0.1:7890
  export ALL_PROXY=socks5://10.0.0.1:1080
  ./bootstrap.sh
  ```
- Supported variables: `HTTP_PROXY`, `HTTPS_PROXY`, `ALL_PROXY`, `NO_PROXY` (uppercase only; `bootstrap.sh` exports lowercase equivalents internally).
- `ALL_PROXY` with `socks5://` scheme works for curl/pacman (see ArchWiki: Proxy server).
- No `group_vars` changes needed — proxy is runtime-only, not machine identity.
- `setup_proxy()` in `bootstrap.sh` also overrides `sudo` to `sudo -E` so proxy vars survive into privileged commands.
- Ansible receives proxy vars via a play-level `environment` block (see `ansible/playbook.yml`), ensuring `become: true` tasks also use the proxy.
