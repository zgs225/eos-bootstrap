# eos-bootstrap Runbook

Day-to-day operations for this bootstrap.

## Add a package

Pacman:

```yaml
# ansible/roles/packages/defaults/main.yml
pacman_packages:
  - <new-package>
```

Then re-run:

```bash
./bootstrap.sh
```

AUR:

```yaml
# ansible/roles/packages/defaults/main.yml
aur_packages:
  - <new-aur-package>
```

Pin a package (hold it at the installed version):

```yaml
# ansible/roles/packages/defaults/main.yml
pacman_ignore_pkg: [<package>]
```

`IgnorePkg` is written to `/etc/pacman.conf` by the `pacman_mirror` tasks, so
`pacman -Syu`/`paru -Syu` skip it and print a warning. Every entry needs a
dated comment right above the list explaining what regressed and how to
re-test - see the one for `tailscale`.

## Add a core service

```yaml
# ansible/roles/services/vars/core_services.yml
core_services:
  - <service>.service
```

Then `./bootstrap.sh`. (Service additions go through code review because this file is hardcoded.)

## Add or retune an early-OOM rule

`roles/earlyoom` owns `/etc/default/earlyoom`. Names are matched against
`/proc/PID/comm` — the process name truncated to 15 bytes, never the cmdline.
Find the real name first:

```bash
ps -eo comm | sort -u | grep -E '<pattern>'
```

```yaml
# ansible/roles/earlyoom/defaults/main.yml
earlyoom_ignore_names: # never a victim (killing it breaks the session)
  - <comm-name>
earlyoom_avoid_names: # −300 oom_score, still killable as a last resort
  - <comm-name>
earlyoom_prefer_names: # +300 oom_score, restartable hogs
  - <comm-name>
```

Then:

```bash
ansible-playbook ansible/playbook.yml --tags earlyoom --ask-become-pass
```

`tasks/verify.yml` re-runs the daemon in `--dryrun` and fails the play if any
ignored/avoided name is still being selected, so a stale rule cannot go
unnoticed. Why the lists exist, why `-s 100,100` disables the swap condition,
and how to pick thresholds: `docs/earlyoom.md`.

## Add an optional service

```yaml
# ansible/group_vars/all.yml
optional_services:
  - <service>.service
```

## Add an insecure (HTTP) registry

dockerd refuses plain-HTTP registries unless they are whitelisted. The `docker`
role renders `docker_daemon_config` to `/etc/docker/daemon.json`:

```yaml
# ansible/roles/docker/defaults/main.yml
docker_daemon_config:
  insecure-registries:
    - "172.16.21.59:8080"
```

Address only, **no** `http://` scheme — dockerd rejects scheme-prefixed entries.

The whitelist does not bypass authentication: `docker login <host:port>` is
still needed, and credentials land in `~/.docker/config.json`, which is
user-scoped and therefore not managed by this repo.

```bash
ansible-playbook ansible/playbook.yml --tags docker   # deploy + validate + restart
docker info | grep -A3 'Insecure Registries'
```

The role runs `dockerd --validate` before the restart handler, so a malformed
file fails the play while the running daemon keeps its previous config. The
tell that plain HTTP is in use is the scheme in a pull error:

```bash
docker pull 172.16.21.59:8080/probe:latest
# Error response from daemon: … HEAD request to http://172.16.21.59:8080/v2/probe/…
```

## Add a NetworkManager connection

Drop a `.nmconnection` file into `ansible/roles/network/files/nmconnection/`. Permissions are forced to `0600` (root) at deploy time.

## Add a kernel tunable

Edit `ansible/roles/kernel/templates/sysctl.d.conf.j2`. The handler `Apply sysctl` re-applies on change.

## Add a kernel module

Edit `ansible/roles/kernel/defaults/main.yml`:

```yaml
kernel_modules:
  - <module-name>
```

`exfat` is preloaded there on purpose: when pacman replaces
`/usr/lib/modules/<running-version>` during a kernel upgrade, any module that
is *not* already in memory becomes unloadable until the next reboot, so an
exFAT stick fails to mount with "kernel does not support exfat" (udisks2 reads
`/proc/filesystems`). Check with `grep exfat /proc/filesystems` after a reboot.

## /tmp backing store (disk, not tmpfs)

`/tmp` is deliberately on disk: tmpfs pages are shmem, which can only be
reclaimed through swap (zram here, so it costs RAM twice), whereas a
disk-backed `/tmp` uses page cache. Arch's default is tmpfs, so the
`kernel/tmpdir` tasks do three things:

```bash
ansible-playbook ansible/playbook.yml --tags tmpdir
```

1. `systemctl mask tmp.mount` — removes the upstream tmpfs default.
2. Strips a `tmpfs /tmp` line from `/etc/fstab` (leaves other `/tmp` entries alone).
3. Deploys `/etc/tmpfiles.d/tmp.conf`, which **overrides** the vendor file and
   therefore restates its age rules:

   ```
   D! /tmp 1777 root root 0      # clear at boot only
   D /tmp 1777 root root 10d     # long uptimes: daily systemd-tmpfiles --clean
   D /var/tmp 1777 root root 30d
   ```

   No extra timer is needed: `systemd-tmpfiles-clean.timer` already runs
   `systemd-tmpfiles --clean` daily. Check it with:

   ```bash
   systemctl list-timers systemd-tmpfiles-clean.timer
   sudo systemd-tmpfiles --clean --dry-run   # what would be removed right now
   ```

   A file is only removed once its atime, mtime **and** ctime are all older
   than the age, so freshly created files survive the next clean run.

**These apply on the next boot** — the live tmpfs mount is intentionally not
unmounted. Verify after a reboot:

```bash
findmnt /tmp            # empty = on disk now
systemctl is-enabled tmp.mount   # masked
```

Rollback: `sudo systemctl unmask tmp.mount` and re-add the fstab line
`tmpfs /tmp tmpfs defaults,noatime,mode=1777 0 0`.

## Add a user group

```yaml
# ansible/group_vars/all.yml
user_groups:
  - <group-name>
```

## Add a polkit rule

Drop a `.rules` file into `ansible/roles/user/files/polkit/`.

## Lint

```bash
tests/lint.sh
```

## Idempotency check

```bash
tests/idempotency.sh
```

## Re-apply dotfiles only

```bash
chezmoi update --init
```

The `--init` flag regenerates `~/.config/chezmoi/chezmoi.toml` from the dotfiles repo's `.chezmoi.<format>.tmpl` before applying, so edits to that template take effect on the next re-run.

## Encrypted dotfiles (age)

When your dotfiles repo contains files encrypted with
[age](https://age-encryption.org) (files with an `.age` suffix in the chezmoi
source state), enable the encryption guard:

```yaml
# ansible/group_vars/all.yml
dotfiles_use_encryption: true
```

Before running `./bootstrap.sh`, place your age private key:

```bash
mkdir -p ~/.config/chezmoi
# Paste or copy your age identity into this file:
vim ~/.config/chezmoi/key.txt
```

Alternatively, set `AGE_KEY_FILE` to point to your identity:

```bash
export AGE_KEY_FILE=/path/to/age-identity
./bootstrap.sh
```

If `dotfiles_use_encryption` is `true` but no identity is found, `bootstrap.sh`
will `die` with a clear message before invoking chezmoi. The `age` binary is
installed by the `packages` Ansible role.

The encryption recipient configuration (`[encryption.age] recipient`) lives in
the dotfiles repo at `.chezmoi/chezmoi.toml` — do not manage it here.

## Re-apply Ansible only

```bash
ansible-playbook ansible/playbook.yml --ask-become-pass
```

## Update mise tool versions

Edit `~/.config/mise/config.toml` in the dotfiles repo, then `chezmoi update --init` triggers `run_once_after_*` which runs `mise install`.

Toolchains like Go are managed **exclusively** by mise: the pacman `go`
package is listed in `packages_pacman_absent` and removed on every
bootstrap run, because an independently upgraded pacman Go clashes with
mise's GOROOT (`compile: version ... does not match go tool version`).

## Smoke test (fresh VM)

1. Boot EndeavourOS installer, install base system.
2. Install git: `sudo pacman -S git`.
3. `git clone <this-repo> && cd eos-bootstrap`.
4. Edit `ansible/group_vars/all.yml` to set `dotfiles_repo` to your dotfiles repo URL.
   Optionally set `dotfiles_branch` to clone a specific branch on first init
   (leave empty for the remote's default branch).
   If the dotfiles repo contains age-encrypted files, set
   `dotfiles_use_encryption: true` and place your age private key at
   `~/.config/chezmoi/key.txt` (or set `$AGE_KEY_FILE`).
5. If running inside a Proxmox/QEMU/KVM guest, also set `vm_services` to the
   list of systemd units to enable (see the variable's inline comment for the
   standard Proxmox set). On bare metal, leave it as `[]`.
6. `./bootstrap.sh`.
7. Verify: `systemctl is-active NetworkManager docker`, `i3` starts at login,
   `mise list` shows go/python/node/rust. On a VM guest, also verify
   `systemctl is-active qemu-guest-agent cloud-init-local cloud-init
   cloud-config cloud-final`.

## Add a VM-specific service (cloud-init, qemu-guest-agent)

The packages `cloud-init` and `qemu-guest-agent` are installed by default in
`ansible/roles/packages/defaults/main.yml`. Service enablement is
controlled separately by the `vm_services` list in `group_vars/all.yml`:

```yaml
# ansible/group_vars/all.yml
vm_services:
  - cloud-init-local.service
  - cloud-init.service
  - cloud-config.service
  - cloud-final.service
  - qemu-guest-agent.service
```

Then re-run `./bootstrap.sh`. The `packages` role's `cloud_init.yml` task
enables and starts each listed service. Leave `vm_services: []` for
bare-metal installs; the packages are harmless when not in a VM (cloud-init
no-ops without a datasource, qemu-guest-agent no-ops without the virtio
 serial channel).

## Chinese input not working

1. Confirm packages installed: `pacman -Q fcitx5 fcitx5-chinese-addons fcitx5-gtk fcitx5-qt fcitx5-configtool`
2. Confirm daemon running: `pgrep -a fcitx5` (empty = not started; check i3 config has `exec --no-startup-id fcitx5 -d`)
3. Confirm env vars in X session: `echo "$GTK_IM_MODULE $QT_IM_MODULE $XMODIFIERS $SDL_IM_MODULE"` should print `fcitx fcitx @im=fcitx fcitx`. If blank, `~/.xprofile` is not being sourced — verify `startx` chain in `~/.zprofile`.
4. Run `fcitx5-diagnose` and read the output.
5. Open `fcitx5-configtool` to verify Pinyin is listed under "Available Input Methods" and ticked under "Current Input Methods".

## Fingerprint stopped working after a libfprint upgrade

Every pacman upgrade of `libfprint` restores the stock driver at
`/usr/lib/libfprint-2.so.2.0.0`, wiping the FocalTech proprietary shim that the
`fingerprint` role injects there. fprintd then reports "No devices available".

1. Confirm the shim is gone:

   ```bash
   patchelf --print-needed /usr/lib/libfprint-2.so.2.0.0 | grep shim
   ```

   No output = driver lost.
2. Re-inject the driver:

   ```bash
   sudo /usr/local/sbin/focaltech-restore-driver
   # or: ansible-playbook ansible/playbook.yml --tags fingerprint
   ```

3. Verify: `fprintd-list $USER` lists a device again.

The pacman hook `/etc/pacman.d/hooks/focaltech-libfprint-restore.hook`
(deployed by the role) re-injects the driver automatically after every future
libfprint upgrade, so this only matters if the hook itself was ever missing.

## Bluetooth disappears (MT7922 combo card, `usb 3-10`)

Symptom: no `hci0`, `bluetoothctl list` empty, `bluetooth.service` inactive with
`ConditionPathIsDirectory=/sys/class/bluetooth` unmet, eww Bluetooth widget dead.

1. Confirm it is USB enumeration, not bluez:

   ```bash
   journalctl -k -b | grep -E 'usb 3-10|btusb'
   lsusb | grep 13d3
   ```

   `usb 3-10: device descriptor read/64, error -110` followed by
   `device not accepting address, error -62` means the USB half of the radio is
   wedged. Copy the trace immediately — journald only keeps ~8 days here:
   `journalctl -k -b > /tmp/bt-wedge-$(date +%F).log`.

2. **Do not suspect the kernel.** This was investigated on 2026-10-08 and is
   settled: the identical failure reproduced on the *previous* kernel after a
   downgrade to 7.2.7, and survived `btusb`/`mt7921e` reloads, an xHCI
   unbind/rebind of `0000:00:14.0`, and an ASUS WMI rfkill power cycle — while
   webcam, card reader and fingerprint on the same controller re-enumerated
   fine. Only a full power drain cleared it, and Bluetooth was working again on
   the *unpinned* 7.2.7 by 2026-10-25.

3. Power drain: `systemctl poweroff`, unplug the AC adapter, hold the power
   button 30-60 s, plug back in, cold boot.

4. Verify: `lsusb | grep 13d3` shows `13d3:3568`, `bluetoothctl show` reports
   `Powered: yes`, and `bluetoothctl --timeout 6 scan on` finds devices.

Never work around this by pinning `linux`: it protects nothing and costs every
kernel fix in between (the 2026-10-08 pin was based on exactly this wrong
conclusion — see the `pacman_ignore_pkg` comment in
`ansible/roles/packages/defaults/main.yml`). If it ever recurs right after a
Windows session, disable Windows fast startup first.

## tailscale data plane dead after an upgrade (1.106.4, 2026-12-09)

Symptom: every host-side path into the tailnet and the home LAN times out —
`ssh router`, `kubectl` (`k3sserver01.yuez.me` = 192.168.2.21), the NAS socks
ports — while `tailscale status` looks fine, `tailscale ping` answers, and
`netcheck`/`Health` report nothing wrong. The dead part is WireGuard: no peer
ever shows a handshake (`LastHandshake` zero, `rx=0`) and the journal repeats
`open-conn-track: timeout opening ... lastRecv=never`.

1. Test the data plane, not disco. `tailscale ping` falls back to DERP and keeps
   answering with no WireGuard session at all; `--tsmp` needs the tunnel:

   ```bash
   tailscale ping --tsmp -c 2 100.64.0.8   # timeout = no tunnel
   ```

2. Rule out mihomo's TUN. On this box `100.64.0.0/16` and `192.168.2.0/23` sit
   in the TUN's `route-exclude-address`, so host traffic never enters mihomo and
   switching clash's `tailscaled` group cannot fix (or cause) this. Confirm by
   disabling the TUN, re-running step 1, then re-enabling it:

   ```bash
   curl -X PATCH --unix-socket /run/clash-verge-service/users/1000/verge-mihomo.sock \
     http://localhost/configs -H 'Content-Type: application/json' -d '{"tun":{"enable":false}}'
   # ...step 1 again, then the same call with "enable":true
   ```

   A healthy peer can also check us from the other side:
   `ssh bj2 'tailscale ping --tsmp 100.64.0.14'`.

3. Still timing out with the TUN off → the client itself regressed (the
   `1.104.7 → 1.106.4` upgrade on 2026-12-07 did). Roll back, verify, keep the pin:

   ```bash
   sudo pacman -U /var/cache/pacman/pkg/tailscale-1.104.7-1-x86_64.pkg.tar.zst
   sudo systemctl restart tailscaled
   tailscale ping --tsmp -c 2 100.64.0.8   # pong = fixed
   ```

   `tailscale` is held by `pacman_ignore_pkg`
   (`ansible/roles/packages/defaults/main.yml`). To pick up a fix upstream,
   remove the pin, upgrade, and accept it with step 1 — not with `tailscale
   status`.

## pacman refresh fails on the lizardbyte repo

The `[lizardbyte]` repo (sunshine builds, configured in
`/etc/pacman.d/lizardbyte.conf` by the packages role's `sunshine` task) fetches
its database from github.com. When GitHub is unreachable, `pacman -Sy` fails on
that one repo and aborts the whole play before later roles run.

Workaround for urgent single packages:

```bash
pacman -S --needed <pkg>   # no refresh; the Arch mirrors' DBs usually sync fine
```

Then re-run the playbook once GitHub is reachable again.

## Configure keyd (system-wide key remapping)

`keyd` runs as `keyd.service` (enabled in `core_services`) and reads its config from `/etc/keyd/default.conf`. The file is a Jinja2 template deployed by Ansible from `ansible/roles/packages/templates/keyd/default.conf.j2`. Re-running `./bootstrap.sh` (or `ansible-playbook ansible/playbook.yml`) hot-reloads via `keyd reload` (handler `Reload keyd`).

This machine uses i3 `$mod = Alt` plus keyd remapping `Alt+c/v/x/a → Ctrl+c/v/x/a` so the same key combo acts as both the i3 modifier and a GUI-style shortcut.

To change the system-wide layer mapping:

1. Edit `ansible/roles/packages/templates/keyd/default.conf.j2`.
2. Run `./bootstrap.sh` (or just `ansible-playbook ansible/playbook.yml --tags keyd`).
3. Verify: `sudo keyd listen` for live layer-state changes; `sudo journalctl -fu keyd` for daemon logs.

Per-application overrides (e.g. whitelisting wezterm so native `Alt+c/v` keeps working) live in the **dotfiles repo** at `~/.config/keyd/app.conf` and are applied by `keyd-application-mapper` at runtime. After editing, send the running mapper a `USR1` to reload:

```bash
pkill -USR1 -f keyd-application-mapper
```

On i3 the mapper follows the focused window through i3's IPC socket instead of
the fragile python-xlib event loop. It reconnects and re-syncs by itself after
an i3 restart, and it should sit at ~0% CPU. Health check:

```bash
ps -o pid,pcpu,etime,cmd -C python3 | grep keyd-application-mapper
cat ~/.config/keyd/app.log        # line-buffered; 'i3 detected' on startup
```

If it ever reaches a full CPU core, restart it (i3 only starts it at login, so
nothing else will):

```bash
pkill -f keyd-application-mapper; keyd-application-mapper -d
```

After the first bootstrap the user must re-login once so the `keyd` group is active for the mapper to reach `/run/keyd.socket`.

## Update or reinstall a vendored system font

The packages role installs a few non-package fonts by vendoring their
archive under `ansible/roles/packages/files/` and extracting them into
`/usr/local/share/fonts/<name>/` via an idempotent `copy` + `unarchive`
chain. The `Refresh font cache` handler runs `fc-cache -f` only when the
unarchive task reports `changed`.

To refresh (currently: 崇羲篆體 / Chong Xi Small Seal):

1. Drop the new `chongxi_seal.zip` over
   `ansible/roles/packages/files/chongxi_seal.zip`.
2. Update `chongxi_seal_source_sha256` in
   `ansible/roles/packages/defaults/main.yml` to match.
3. Re-run the role (or just the tag):

   ```bash
   ansible-playbook ansible/playbook.yml --tags chongxi_seal
   ```

4. Verify with fontconfig:

   ```bash
   fc-list | grep -i 'chong xi small seal'
   ```

## Default font stacks (`fonts`)

The `fonts` role installs `inter-font` (from `extra`) and deploys
`/etc/fonts/local.conf`, which sets the three generic families:

| generic family | preference order |
|----------------|------------------|
| `sans-serif` | Inter → Noto Sans CJK SC → DejaVu Sans |
| `serif` | Source Han Serif CN → Noto Serif CJK SC → DejaVu Serif |
| `monospace` | JetBrains Mono → JetBrainsMono Nerd Font → LXGW WenKai Mono → DejaVu Sans Mono |

Apply (no `--ask-become-pass` needed — sudo is passwordless for `wheel`):

```bash
ansible-playbook ansible/playbook.yml --tags fonts           # package + config
ansible-playbook ansible/playbook.yml --tags fonts_pacman    # inter-font only
ansible-playbook ansible/playbook.yml --tags fonts_localconf # /etc/fonts/local.conf only
```

### Why `local.conf` and not a `conf.d/` drop-in

`conf.d/51-local.conf` includes `local.conf`, so these stacks are registered at
position **51** — before `60-latin.conf`/`60-generic.conf`. Move the same
`<prefer>` lists into a `conf.d/6x-*.conf` (or into a prefix-less
`conf.d/local.conf`, which sorts after every numbered file) and they lose to the
distro's lists: `fc-match sans-serif` silently falls back to DejaVu Sans.
Loading order is not cosmetic here; `fc-match` is what proves it.

User-level overrides stay in `~/.config/fontconfig/fonts.conf` (dotfiles repo,
loaded at 50 via `50-user.conf`). That file is processed *before* `local.conf`,
so a user preference still outranks these system defaults. Do not move it into
this repo — Ansible never writes under `~`.

Explicit Windows/Office family requests are not affected: they keep resolving
through `59-ms-cjk-alias.conf` plus the generated faces (see the next section).
One generic-side change is expected: `fc-match ':charset=4e2d'` now resolves to
Noto Sans CJK SC instead of Microsoft YaHei.

### Verify

```bash
pacman -Q inter-font                 # inter-font 4.1-1
fc-match 'Inter'                     # Inter.ttc: "Inter" "Regular"
fc-match sans-serif                  # Inter
fc-match serif                       # Source Han Serif CN
fc-match monospace                   # JetBrains Mono
fc-match -s monospace | head -4      # JetBrains Mono → JetBrainsMono Nerd Font → LXGW WenKai Mono → DejaVu Sans Mono
fc-match ':charset=4e2d'             # Noto Sans CJK SC
fc-match ':family=Microsoft YaHei'   # MicrosoftYaHei.otf (ms-cjk-alias, unchanged)
```

No restart and no `fc-cache` is needed for an alias change — fontconfig re-reads
its configuration per process. The role's `Refresh font cache for fonts` handler
(unique name; handler names share one namespace across roles) exists only for a
freshly installed font package. Already-running applications keep the fonts they
resolved earlier; restart them to pick up the new stacks.

## CJK alias fonts for WPS / Word documents (`ms-cjk-alias`)

Chinese documents ask for fonts that cannot be installed (Microsoft's 宋体/
黑体/微软雅黑/等线, Apple's 华文*, 方正*). Two mechanisms cover them:

1. **Real fonts from packages, preferred.** Before faking a family, check
   whether a package ships a real face for that style — `paru -Ss <关键词>`.
   Currently used: `ttf-fangzheng` and `ttf-foundertype-sc-fonts` (方正 仿宋/
   书宋/楷体/黑体/小标宋/隶书/魏碑/行楷…), `ttf-zhuque-fangsong-bin` (朱雀仿宋,
   OFL — the source for the 仿宋 aliases), `ttf-canger-shuyuan` (真圆体, 5
   weights), `ttf-lxgw-wenkai` (真楷体, the source for the 楷体 aliases).
2. **Renamed OFL sources for the names no package can provide.**
   `ansible/roles/packages/files/ms_cjk_alias_fonts/generate_ms_cjk_alias_fonts.py`
   writes fonts into `/usr/share/fonts/ms-cjk-alias/` whose family names ARE the
   missing names. Only OFL sources (思源黑体/思源宋体/霞鹜文楷/朱雀仿宋) are ever
   renamed: OFL forbids reusing the *source's* Reserved Font Names, nothing
   else. The commercial 方正 fonts are **never** renamed, only installed.

The fontconfig aliases in `59-ms-cjk-alias.conf` are the third mechanism, for
the apps that DO consult fontconfig (LibreOffice, GTK/Qt text stacks).

### Why it is needed (the "黑块" root cause)

WPS keeps its own font list and never consults fontconfig aliases for document
fonts. For a family it does not have it falls back to a single generic CJK face,
which ships one weight. On a **bold** run WPS then finds no Bold face in the
resolved family and synthesises one itself, and the result is a solid black mass
instead of glyphs — characters render as black blocks in bold runs only.

So the breakage is not "font missing", it is "the resolved family has no real
Bold face". Three consequences drive the design:

- every target family ends up with **both** a Regular and a Bold face;
- where a package already provides the Regular, only the missing Bold is
  generated (`REAL` in the table) so WPS never sees two Regular faces;
- the OS/2 + head weight metadata is **normalised** to 400/700 with the
  BOLD/REGULAR bits set. A face copied straight from a Light/Medium source would
  otherwise stay invisible to WPS's bold lookup and the black blocks return.

Verify the whole table resolves (exits non-zero on a gap):

```bash
cd ansible/roles/packages/files/ms_cjk_alias_fonts
MS_CJK_ALIAS_TIER=1 python3 generate_ms_cjk_alias_fonts.py --check
```

Diagnosing a specific document (which face does WPS actually use?):

```bash
strace -f -e trace=openat -o /tmp/wps.strace et some.xlsx
# …scroll the document… then:
grep -o -E '"/usr/share/fonts/[^"]*\.(ttf|otf)"' /tmp/wps.strace | sort -u
```

A correct bold run opens e.g. `ms-cjk-alias/DengXian-Bold.otf`; a broken one
opens nothing but `fangzheng/fangzhengfangsong_gbk.ttf`. Note that WPS also pops
a "font is not available, substitute?" dialog for families it cannot resolve at
all — that dialog's pixels are easy to mistake for the black blocks in a
screenshot.

### Regenerating / extending coverage

Every alias entry is a **full copy** of its source face (~8.5 MB sans, ~12 MB
serif, ~24 MB kai, per face), so coverage is tiered; the task passes
`ms_cjk_alias_tier` (default 1). Add the package to `aur_packages` first if a
real font exists for the style.

```bash
cd ansible/roles/packages/files/ms_cjk_alias_fonts
# what a tier would install, with the disk cost per face
MS_CJK_ALIAS_TIER=1 python3 generate_ms_cjk_alias_fonts.py --list
# install / refresh (known limitation: LXGW WenKai has no Bold, so kai
# families use its Medium, and italic CJK runs still have no dedicated face)
sudo -E MS_CJK_ALIAS_TIER=1 python3 generate_ms_cjk_alias_fonts.py
sudo fc-cache -f
```

Generation is idempotent: a manifest (`/usr/share/fonts/ms-cjk-alias/.manifest.json`)
records the generator version plus each source's mtime/size, so editing the
family table or the script regenerates exactly what changed and removes faces
that are no longer produced. WPS caches its font list at startup — restart it
after a change.
