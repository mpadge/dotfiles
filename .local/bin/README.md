# ~/.local/bin

Backup of the live scripts in `~/.local/bin`. The live copies are the
originals; this directory is an archive (refresh it with `make lb`).

## Task planning for the Obsidian vault

Three files work together and must stay in the same directory.

| File | What it does |
|---|---|
| `tasks` | Keeps the task checkboxes of the vault's task folder consistent: `tasks done SS-03`, `reopen`, `drop`, `part`, `sync`, `check`, `update`. Run `tasks help`. |
| `conky.bash` | Shows outstanding tasks on the desktop with conky. `conky.bash` starts or replaces the window, `conky.bash stop` stops it. |
| `conky.lua` | Draws the panels for `conky.bash` (fonts, colours, shapes). Not run directly. |

They are generic: all vault-specific data is found through the task folder.

- **Task folder:** `$TASKS_PATH` (exported in `~/.bashrc`), or the current
  directory if that is unset and it holds a `daily.md`. The folder holds
  `daily.md`, `weekly.md`, `monthly.md` and `<project>/tasks.md`. The formats
  and status rules are documented in that folder's `AGENTS.md`.
- **Files found next to the script:** `tasks` calls `conky.bash`, which loads
  `conky.lua`, through `readlink -f`, so symlinks into this directory work.
- **Started from leftwm:** `~/.config/leftwm/themes/*/up` and `down` call
  `$HOME/.local/bin/conky.bash` and `... stop`.

Requirements: bash, awk, GNU date and sed, `conky` (with Lua and cairo), and
optionally `xrandr`, `xprop` and `xdotool` (screen size, no picom shadow).
