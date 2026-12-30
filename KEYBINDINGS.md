# Keyboard shortcuts

A cheat sheet for the bindings set in these dotfiles, plus the most useful
defaults of the tools they configure. The config files are the source of
truth; if this sheet disagrees with them, the config wins.

| Area | Defined in |
| --- | --- |
| Sway | `dot_config/sway/config.tmpl` |
| tmux | `dot_tmux.conf` |
| lazygit | `dot_config/lazygit/config.yml` |
| zsh | `dot_config/zsh/dot_zshrc` |
| Neovim | `dot_config/nvim/init.lua`, `lua/config/keymaps.lua`, `lua/plugins/*.lua`, `lua/kickstart/plugins/gitsigns.lua` |
| Waybar clicks | `dot_config/waybar/config` |

In Neovim, `<Space>sk` searches every live keymap, and pausing after
`<Space>` pops up which-key.

## Sway

`Super` is the Windows/logo key (`$mod`). Directions work with either
`h j k l` or the arrow keys.

### Apps and session

| Keys | Action |
| --- | --- |
| `Super+Enter` | Terminal (foot) |
| `` Super+` `` | Drop-down terminal (press again to hide) |
| `Super+Ctrl+Shift+Enter` | Terminal attached to tmux session `main` |
| `Super+Ctrl+Alt+Shift+Enter` | Terminal with the dotfiles tmux layout |
| `Super+d` | App launcher (wofi) |
| `Super+Shift+Ctrl+n` | LibreWolf, new window |
| `Super+Shift+Ctrl+p` | LibreWolf, private window |
| `Super+Shift+q` | Close the focused window |
| `Super+Shift+c` | Reload the sway config |
| `Super+Shift+e` | Session menu: lock, log out, suspend, reboot, shut down |
| `Super+Shift+Ctrl+l` | Lock the screen |
| `Super+Shift+t` | Toggle the dark/light theme |
| `Super+Pause` | Passthrough mode: sway ignores all keys until `Super+Pause` again |

### Screenshots, clipboard, notifications

| Keys | Action |
| --- | --- |
| `Super+Print` | Screenshot the current monitor to `~/Pictures/Screenshots` |
| `Super+Shift+Ctrl+Print` | Screenshot a selected area to `~/Pictures/Screenshots` |
| `Super+Shift+Print` | Select an area and annotate it in swappy (`Ctrl+c` in swappy copies it) |
| `Super+Shift+v` | Clipboard history picker (images show thumbnails) |
| `Super+n` | Dismiss the newest notification |
| `Super+Shift+n` | Bring back the last dismissed notification |
| `Super+Ctrl+n` | Recent notifications in wofi; the chosen one is copied to the clipboard |
| `Super+Shift+d` | Toggle do-not-disturb (notifications wait until it's off) |

### Media keys

These also work while the screen is locked.

| Keys | Action |
| --- | --- |
| Volume up / down | ±5% (capped at 100%) |
| Mute | Mute the speakers |
| Mic mute | Mute the microphone |
| Play/Pause, Next, Previous, Stop | Control the active media player |

### Windows

| Keys | Action |
| --- | --- |
| `Super+h/j/k/l` or `Super+arrows` | Move focus |
| `Super+Shift+h/j/k/l` or `Super+Shift+arrows` | Move the window |
| `Super+b` / `Super+v` | Next window splits horizontally / vertically |
| `Super+s` | Stacked layout |
| `Super+w` | Tabbed layout |
| `Super+e` | Toggle the split direction |
| `Super+f` | Fullscreen |
| `Super+Shift+Space` | Toggle floating |
| `Super+Space` | Switch focus between floating and tiled windows |
| `Super+a` | Focus the parent container |
| `Super+Shift+-` | Send the window to the scratchpad |
| `Super+-` | Show/cycle scratchpad windows |
| `Super+left drag` | Move a window |
| `Super+right drag` | Resize a window |

### Workspaces

| Keys | Action |
| --- | --- |
| `Super+1` … `Super+9`, `Super+0` | Go to workspace 1–9, 10 |
| `Super+Shift+1` … `Super+Shift+0` | Move the window to workspace 1–10 |

On the home monitor layout, workspaces 1–5 are fixed to monitors: 1 bottom
center, 2 left, 3 right, 4 middle center, 5 top. Discord and the Steam client
open on the middle center monitor when it is connected; Steam games on the bottom one.

### Resize mode

`Super+r` enters resize mode; `Enter` or `Escape` leaves it.

| Keys | Action |
| --- | --- |
| `h` / `Left` | Narrower |
| `l` / `Right` | Wider |
| `k` / `Up` | Shorter |
| `j` / `Down` | Taller |

## Waybar (mouse)

| Click | Action |
| --- | --- |
| Power icon | Session menu (lock, log out, suspend, reboot, shut down) |
| Coffee cup | Keep the screen awake (no idle lock) until clicked again |
| Bell | Toggle do-not-disturb; right click: recent notifications |
| Sun/moon icon | Toggle the dark/light theme |
| Monitor icon | Open/close wdisplays |
| Volume, left click | Open/close the volume mixer (pwvucontrol) |
| Volume, right click | Open/close the audio graph (helvum) |
| GPU, left click | Open/close nvtop |
| GPU, middle click | Open/close nvidia-smi |

## foot (terminal defaults)

foot is not rebound here; these are its defaults.

| Keys | Action |
| --- | --- |
| `Ctrl+Shift+c` / `Ctrl+Shift+v` | Copy / paste |
| `Ctrl+Shift+r` | Search the scrollback |
| `Shift+PageUp` / `Shift+PageDown` | Scroll |
| `Ctrl+Shift+o` | Pick a URL on screen to open |
| `Ctrl+Shift+n` | New terminal in the same directory |
| `Ctrl++` / `Ctrl+-` / `Ctrl+0` | Bigger / smaller / reset font |

## tmux

The prefix is `Ctrl+a` (written `C-a` below). Mouse support is on, and
windows and panes are numbered from 1.

### Custom bindings

| Keys | Action |
| --- | --- |
| `C-a C-a` | Send a literal `Ctrl+a` to the program |
| `Ctrl+h/j/k/l` | Move between panes; inside Neovim, between its windows first (no prefix) |
| `C-a C-l` | Clear the screen (plain `Ctrl+l` now moves panes) |
| `C-a T` | Session picker (sesh + fzf; see below) |
| `C-a G` | lazygit in a popup |
| `C-a C-s` / `C-a C-r` | Save / restore all sessions now (tmux-resurrect) |
| `C-a Escape` | Copy mode (vi keys) |
| `C-a g` | Open the pane's directory in gThumb |
| `C-a f` | Open the pane's directory in Thunar |
| `Alt+p` | Paste the tmux buffer (no prefix) |
| Copy mode `v` / `y` | Start selection / copy |
| Mouse drag in copy mode | Copy to the system clipboard |

Sessions are saved every 15 minutes and restored when the tmux server
starts, so they survive reboots.

In the `C-a T` picker: `Tab`/`Shift+Tab` move, `Ctrl+a` all, `Ctrl+t` tmux
sessions, `Ctrl+g` configs, `Ctrl+x` zoxide dirs, `Ctrl+f` find a directory,
`Ctrl+d` kill the selected session.

### From tmux-sensible

| Keys | Action |
| --- | --- |
| `C-a R` | Reload `~/.tmux.conf` |
| `C-a a` | Last window |
| `C-a C-p` / `C-a C-n` | Previous / next window |

### Common tmux defaults

| Keys | Action |
| --- | --- |
| `C-a c` | New window |
| `C-a ,` | Rename the window |
| `C-a 1` … `C-a 9` | Go to window N |
| `C-a %` / `C-a "` | Split left/right / top/bottom |
| `C-a` arrows | Move between panes |
| `C-a z` | Zoom the pane |
| `C-a x` | Kill the pane |
| `C-a d` | Detach |
| `C-a s` | Session tree |
| `C-a [` | Copy mode |

## zsh

The line editor uses vi mode (zsh-vi-mode): `Esc` for normal mode, `i`/`a`
to insert.

| Keys | Mode | Action |
| --- | --- | --- |
| `Up` / `Ctrl+p` | insert | Previous history entry matching what's typed |
| `Down` / `Ctrl+n` | insert | Next matching history entry |
| `k` / `j` | normal | Same, from normal mode |
| `?` | normal | Incremental history search backwards |
| `Alt+s` | any | sesh session picker |
| `Ctrl+r` | insert | Fuzzy-search history (fzf) |
| `Ctrl+t` | insert | Fuzzy-pick a file and insert its path |
| `Alt+c` | insert | Fuzzy-pick a directory and cd into it |
| `→` or `End` | insert | Accept the grey autosuggestion |

`z <dir>` jumps to a frequently used directory (zoxide); `zi` picks one
interactively.

## Neovim

The leader is `Space`.

### General

| Keys | Action |
| --- | --- |
| `Esc` | Clear search highlighting |
| `Ctrl+h/j/k/l` | Move between windows, and on into tmux panes at the edge |
| `Q` | Record a macro (`q` is disabled to avoid accidental recording) |
| `Esc Esc` (terminal) | Leave terminal mode |
| `Space e` | File explorer (mini.files) at the current file; `=` applies edits |
| `Space f` | Format the buffer (normal or visual) |
| `Space q` | Diagnostics to the location list |
| `Space xx` / `Space xX` | Diagnostics list: project / this buffer (Trouble) |
| `Space xs` | Symbols outline (Trouble) |
| `Space xq` | Quickfix list (Trouble) |
| `Space pr` | Restore the session saved for this directory |
| `Space pl` | Restore the last session |
| `Space ps` | Pick a saved session |
| `Space pd` | Don't save this session on exit |
| `[d` / `]d` | Previous / next diagnostic |
| `Ctrl+w d` | Show diagnostics under the cursor |
| `gcc` / `gc` | Toggle comment (line / motion or selection) |
| `gx` | Open the path or URL under the cursor |
| `[Space` / `]Space` | Add a blank line above / below |
| `[s` / `]s` | Previous / next misspelling (spell check is on in Markdown, commit messages and text) |
| `z=` / `zg` | Suggest spellings / add the word to the dictionary |
| `Space tm` | Toggle Markdown rendering (Markdown files) |

### Search (Telescope)

| Keys | Action |
| --- | --- |
| `Space Space` | Open buffers |
| `Space sf` | Find files |
| `Space sF` | Find files, following symlinks |
| `Space sg` | Live grep |
| `Space sw` | Grep the word under the cursor |
| `Space s/` | Grep in open files |
| `Space /` | Fuzzy search in the current buffer |
| `Space s.` | Recent files |
| `Space sr` | Resume the last search |
| `Space sd` | Diagnostics |
| `Space sh` | Help tags |
| `Space sk` | Keymaps |
| `Space sn` | Neovim config files |
| `Space ss` | All Telescope pickers |

### LSP (when a language server is attached)

| Keys | Action |
| --- | --- |
| `grd` | Go to definition |
| `grD` | Go to declaration |
| `grr` | References |
| `gri` | Implementations |
| `grt` | Type definition |
| `grn` | Rename |
| `gra` | Code action |
| `gO` | Document symbols |
| `gW` | Workspace symbols |
| `K` | Hover documentation |
| `Ctrl+s` (insert) | Signature help |
| `Space th` | Toggle inlay hints |

### Completion (blink.cmp)

| Keys | Action |
| --- | --- |
| `Ctrl+n` / `Ctrl+p` or `Up` / `Down` | Next / previous item |
| `Ctrl+y` | Accept |
| `Ctrl+Space` | Open the menu, or toggle docs |
| `Ctrl+e` | Close the menu |
| `Ctrl+b` / `Ctrl+f` | Scroll docs |
| `Tab` / `Shift+Tab` | Jump through snippet fields |
| `Ctrl+k` | Toggle signature help |

### Git

| Keys | Action |
| --- | --- |
| `Space gg` | lazygit in a floating window (`e` on a file opens it here) |
| `]c` / `[c` | Next / previous change |
| `Space hs` | Stage/unstage the hunk (or selected lines) |
| `Space hr` | Reset the hunk (or selected lines) |
| `Space hS` / `Space hR` | Stage / reset the whole buffer |
| `Space hp` / `Space hi` | Preview the hunk / inline |
| `Space hb` | Blame the line |
| `Space hd` / `Space hD` | Diff against the index / last commit |
| `Space tb` | Toggle the inline blame |

### Surround (mini.surround)

| Keys | Action |
| --- | --- |
| `sa{motion}{char}` | Add (e.g. `saiw"` quotes a word) |
| `sd{char}` | Delete (e.g. `sd"`) |
| `sr{old}{new}` | Replace (e.g. `sr"'`) |
| `sf` / `sF` | Find the next / previous surrounding |
| `sh` | Highlight the surrounding |

Text objects from mini.ai: `a`/`i` plus a character (`af` function, `aq`
quote, `ab` bracket, …); add `n`/`l` for the next/last one (`cinq`).

### AI

| Keys | Action |
| --- | --- |
| `Space mt` | AI prompt chat |
| `Space mi` | AI prompt inline (normal or visual) |
| `Space mx` | AI actions (normal or visual) |
| `Space mc` | New chat: Claude Code |
| `Space mg` | New chat: Glimmer (local) |
| `Space mo` | New chat: Qwen on Ollama |
| `Space mN` | New chat: OpenAI |
| `Space mG` | New chat: Gemini (HTTP API) |
| `Space mA` | New chat: Gemini CLI (ACP) |
