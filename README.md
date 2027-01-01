# dotfiles

To run ansible from inside the sway session without switching to another tty,
start a shell that is allowed to gain privileges. The session sets
NoNewPrivileges (Steam's container runtime complained it was too open):

```
systemd-run --user -p NoNewPrivileges=no --pty /bin/bash
```


## Defaults, Keys, Assumptions

See [KEYBINDINGS.md](KEYBINDINGS.md) for a cheat sheet of the sway, tmux, zsh and Neovim bindings.


## install debian >12

### change sources.list to sid/unstable

`vi /etc/apt/sources.list`

    # Sid/unstable
    deb http://deb.debian.org/debian/ unstable main contrib non-free non-free-firmware
    deb-src http://deb.debian.org/debian/ unstable main contrib non-free


`apt update && upgrade`

## generate new ssh key

`ssh-keygen -t ed25519 -C "your_email@example.com"`

## New machine: bootstrap.sh (once)

As your normal user:

    bash -c "$(curl -fsSL https://raw.githubusercontent.com/jgrowl/dotfiles/main/bootstrap.sh)"

It installs git, curl, ansible and chezmoi, clones this repo with chezmoi
(asking the machine's feature questions), then runs `dotfiles-sync`. From an
existing clone, run `./bootstrap.sh` instead.

If sudo is missing (Debian installed with a root password), it asks for the
root password once, installs sudo, adds you to the `sudo` group and writes
`/etc/sudoers.d/90-bootstrap-<user>` so sudo works before you log in again.
That file can be deleted after the next login. (Leaving the root password
empty in the installer sets up sudo instead.)

### Pushing

The clone fetches over HTTPS (no credentials needed) and bootstrap sets the
push URL to SSH. To push, either:

* answer yes to "Git over SSH uses the 1Password SSH agent" (desktops): sign
  in to the 1Password app, enable Settings > Developer > Use the SSH agent,
  and keep the GitHub key in 1Password. Git then uses
  `~/.1password/agent.sock`; no private key is stored on the machine.
* or create a key for this machine (`ssh-keygen -t ed25519`) and add its
  public half to GitHub.

For a clone made before this: `git remote set-url --push origin git@github.com:jgrowl/dotfiles.git`.

## Any time: dotfiles-sync

    dotfiles-sync --plan   # show what would change, change nothing
    dotfiles-sync          # pull, regenerate chezmoi config, apply dotfiles, run ansible

Safe to run whenever, on any machine. It pulls only by fast-forward and skips
the pull when the repo has local changes. Options: `--no-pull`,
`--dotfiles-only`, `--system-only`.

## Per-machine configuration

`chezmoi init` asks once per machine for features that cannot be detected and
detects hardware with `scripts/detect-hardware.sh` (GPU vendors, which GPU
drives the display, CPU vendor, VM guest, laptop, Apple hardware, wireless
chip vendors). Everything is stored in the local,
untracked `~/.config/chezmoi/chezmoi.toml`; no hostnames are needed in this
repo.

| Flag | Effect |
|---|---|
| `desktop` | sway session, GUI apps, audio, fonts, desktop config files. Off: shell, tmux, nvim and CLI tools only |
| `useKanshi`, `gaming` | asked only on desktops |
| `dev` | compilers, build tools, `-dev` headers (plus CUDA toolkit with `nvidiaCompute`) |
| `containers` | Debian docker (left alone if `docker-ce` is installed) |
| `ollama` | deploys the ollama user service; the binary is installed by hand |
| `nvidiaCompute` | asked only when an NVIDIA card is detected: headless driver, CUDA runtime, `nvidia-smi` |
| `vmHost` | libvirt, looking-glass, scream, USB passthrough helpers |
| `onePasswordSSH` | asked only on desktops: git over SSH uses the 1Password SSH agent |

Detected, not asked:

| Fact | Effect |
|---|---|
| `hw.system.laptop` (DMI chassis type or a system battery) | tlp (unless power-profiles-daemon is installed), upower, brightnessctl, iw; sway brightness and keyboard-backlight keys |
| `hw.system.vendor = apple` | mbpfan (fan control) |
| `hw.wifi.vendors` contains `broadcom` | firmware-brcm80211 (brcmfmac chips such as the BCM43602; BCM4360 and older need `broadcom-sta-dkms` by hand) |
| Intel GPU on a desktop | intel-media-va-driver (VA-API) |

The NVIDIA desktop driver (OpenGL/Vulkan/X stack) is never installed; displays
run on AMD/Intel. An NVIDIA card without `nvidiaCompute` gets no NVIDIA
packages or tools, which suits a card reserved for VM passthrough.

Typical machines: a desktop (`desktop`, `gaming`, `dev`), a headless NVIDIA
compute box (`nvidiaCompute`, `ollama`, `dev`), and a container host
(`containers`).

`.chezmoiignore` and the `.tmpl` files use this data, so desktop config, NVIDIA
tools, PRIME offload helpers, steam, and VM files only deploy where they apply.

`dotfiles-sync` re-runs `chezmoi init` each time, so hardware changes and new
prompts are picked up automatically. Change a feature later by editing
`~/.config/chezmoi/chezmoi.toml`. Settings in that file survive regeneration
only if `.chezmoi.toml.tmpl` carries them over, so add new settings there.

### Git identity

Shared git settings live in `~/.config/git/config` (managed). Your name and
email are deliberately not in this public repository: set them once per
machine in `~/.gitconfig`, which chezmoi leaves alone and git also reads.

```
git config --global user.name "Your Name"
git config --global user.email "you@example.com"
```

## System setup (ansible)

`dotfiles-sync` runs this as its last step; it can also be run alone:

    ansible/run.sh --plan   # show detected hardware, features, missing packages
    ansible/run.sh          # apply (asks for sudo)

Safe to re-run at any time: it only installs missing packages from the groups
this machine needs (`ansible/group_vars/all.yml`), never upgrades, and never
restarts sway. NVIDIA machines need `contrib non-free non-free-firmware` in
the apt sources. Third-party apt sources (1Password, LibreWolf) are added only
when a selected package needs them; packages with no apt source (yazi, zoom,
ollama) are listed by `--plan` under `install_by_hand`. Sway and
keyd setup only run on desktops.

## Glimmer approval policy tests

Glimmer chats in CodeCompanion use a read-only auto-approval policy
(`dot_config/nvim/lua/config/glimmer_tools.lua`). Rerun its regression tests
after upgrading CodeCompanion or editing the policy:

    scripts/tests/glimmer-policy/run.sh

See `scripts/tests/glimmer-policy/README.md` for what a failure means.

## Upgrading without crashing sway

Replacing sway, wlroots, mesa, libdrm, libinput, or NVIDIA userspace under a
running sway session can crash it. Ansible installs:

- `sysupgrade`: upgrades everything else while sway runs and defers those
  packages. Finish from a TTY with sway stopped: `sysupgrade --all`.
  `sysupgrade --dry-run` shows what would be deferred.
- An apt hook that refuses such upgrades from plain `apt` while sway runs.
  Override once with `sudo apt -o SwayGuard::Allow=true upgrade`.

The package list is `/etc/sway-session-guard/packages`
(source: `ansible/roles/session_guard/files/packages`).


## Installed by hand

Ansible installs everything it can from apt; `ansible/run.sh --plan` lists
what it can't under `install_by_hand`. These come from their own projects:

- **tpm** (tmux plugins):
  `git clone https://github.com/tmux-plugins/tpm ~/.tmux/plugins/tpm`, then
  `Ctrl+a I` inside tmux to install the plugins (catppuccin, resurrect, ...).
- **zim** (zsh framework): https://zimfw.sh/
- **sesh** (tmux session picker): download a release from
  https://github.com/joshmedeski/sesh and put the binary in `~/.local/bin`.
  Inside zsh: `Alt+s`. Inside tmux: `Ctrl+a T`.
- **JetBrainsMono Nerd Font**: unzip
  https://github.com/ryanoasis/nerd-fonts/releases/download/v3.4.0/JetBrainsMono.zip
  into `~/.local/share/fonts/` (check with `fc-list | grep -i nerd`).
- **go**: https://go.dev/doc/install

## Sway session

Sway's config runs `~/.local/bin/sway-session-services`, which publishes the
session environment to systemd, starts `sway-session.target` (waybar, swayidle,
kanshi, mako, discord, 1password, steam, ...), and stops it again when sway
exits. If the bar or tray is missing after a login:

    systemctl --user status sway-session.target
    systemctl --user list-units --state=failed
    systemctl --user show-environment | grep -E 'WAYLAND_DISPLAY|SWAYSOCK'
    journalctl --user -b -u sway-session.target -u waybar

## Notes

Audio: `pactl list short sinks` lists outputs; `pactl set-default-sink <id>`
and `pactl set-sink-volume <id> 100%` change them (or use pwvucontrol from the
waybar volume icon).

GPU passthrough (`vmHost`): find the card's vendor:device IDs with
`lspci -nn` and list them in `/etc/modprobe.d/vfio.conf`.
