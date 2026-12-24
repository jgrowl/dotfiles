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

### lazy.nvim

### change sources.list to sid/unstable

`vi /etc/apt/sources.list`

    # Sid/unstable
    deb http://deb.debian.org/debian/ unstable main contrib non-free non-free-firmware
    deb-src http://deb.debian.org/debian/ unstable main contrib non-free


`apt update && upgrade`

## generate new ssh key

`ssh-keygen -t ed25519 -C "your_email@example.com"`

## New machine: bootstrap.sh (once)

As your normal user (needs sudo):

    bash -c "$(curl -fsSL https://raw.githubusercontent.com/jgrowl/dotfiles/main/bootstrap.sh)"

It installs git, curl, ansible and chezmoi, clones this repo with chezmoi
(asking the machine's feature questions), then runs `dotfiles-sync`. From an
existing clone, run `./bootstrap.sh` instead.

## Any time: dotfiles-sync

    dotfiles-sync --plan   # show what would change, change nothing
    dotfiles-sync          # pull, regenerate chezmoi config, apply dotfiles, run ansible

Safe to run whenever, on any machine. It pulls only by fast-forward and skips
the pull when the repo has local changes. Options: `--no-pull`,
`--dotfiles-only`, `--system-only`.

## Per-machine configuration

`chezmoi init` asks once per machine for features that cannot be detected and
detects hardware with `scripts/detect-hardware.sh` (GPU vendors, which GPU
drives the display, CPU vendor, VM guest). Everything is stored in the local,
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
ulauncher, ollama) are listed by `--plan` under `install_by_hand`. Sway and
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


## dependencies

### tpm

`mkdir -p ~/.tmux/plugins`
`git clone https://github.com/tmux-plugins/tpm ~/.tmux/plugins/tpm`

### tmux

If catppuccin isn't loaded, install the plugins with `Ctrl+a` then `I`.

https://tmuxcheatsheet.com/

### go

https://go.dev/doc/install

### chezmoi

https://www.chezmoi.io/

https://github.com/twpayne/chezmoi

### zim

https://zimfw.sh/


### fzf

### sesh

You have to go to download a release on github or otherwise aquire it. Download, decompress, link in a ~/.local/.bin directory

https://github.com/joshmedeski/sesh

Inside zsh: `Alt+s`. Inside tmux: `Ctrl+a T`.

inside tmux: CTRL+b T

### sway


# Can be used to verify 
systemctl --user show-environment | grep -E 'WAYLAND_DISPLAY|XDG_RUNTIME_DIR|SWAYSOCK'
journalctl --user -u sway-session.target -b
journalctl --user -u swayidle.service -b

systemctl --user disable --now swayidle.service || true
pkill -x swayidle || true
systemctl --user enable --now swayidle.service
journalctl --user -u swayidle.service -b -n 50
ps aux | grep '[s]wayidle'






Used to load sway as a user service, but if it ever crashed, I would be thrown back to a tty and would have to manually restart sway.
I wanted sway to just load automatically as it is primarily what I use. This meant that I had to turn the sway.service into a system level
service so that it could properly re-attach to the right tty. 

ansible installed system level sway-tty1.service
  -> runs sway-service executable
    -> starts sway-session.target
      -> waybar.service
      -> swayidle.service
         -> ~/.local/bin/sway-start-swayidle.sh


# #
# 1) Produce group_vars/all.yml with your current manual packages
mkdir -p group_vars
apt-mark showmanual \
  | sort -u \
  | awk 'BEGIN{print "apt_packages:"} {print "  - " $0}' \
  > group_vars/all.yml





### swayidle & swaylock

systemctl --user daemon-reload
systemctl --user enable --now swayidle.service


### Patched Nerd Fonts

Unzip .zip folder into ~/.local/share/fonts/

fc-list

https://github.com/ryanoasis/nerd-fonts/releases/download/v3.4.0/JetBrainsMono.zip

https://www.nerdfonts.com/font-downloads

https://github.com/ryanoasis/nerd-fonts


### Prompt

starship (https://starship.rs), configured in `dot_config/starship.toml`.


### Audio stuff

#### Search for sink

`pactl list | less`

or

`pactl list | grep game`

#### Set sink id

pactl set-default-sink 56

#### Set volume

pactl set-sink-volume 56 100%


#### GPU Passthrough notes

0e:00.0 VGA compatible controller [0300]: Advanced Micro Devices, Inc. [AMD/ATI] Navi 33 [Radeon RX 7600/7600 XT/7600M XT/7600S/7700S / PRO W7600] [1002:7480] (rev cf)



0f:00.0 VGA compatible controller [0300]: NVIDIA Corporation AD104 [GeForce RTX 4070 Ti] [10de:2782] (rev a1)

0f:00.1 Audio device [0403]: NVIDIA Corporation AD104 High Definition Audio Controller [10de:22bc] (rev a1)

Put these ids in
/etc/modprobe.d/vfio.conf



