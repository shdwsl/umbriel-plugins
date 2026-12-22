# Action Status — Desktop Widget for Noctalia (Umbriel)

A desktop widget that shows currently running Gitea Actions and GitHub Actions
pipelines in a single column. Each row names the provider, run number, workflow
and current step; clicking a row opens the run in the browser.

## Features

- Lists active (queued, waiting or running) workflow runs from Gitea Actions via
  `gt` and GitHub Actions via `gh`.
- Also shows recently finished pipelines with their result (successful, failed,
  cancelled, skipped) when **Show completed pipelines** is enabled.
- Sorts pipelines by start time, newest first; active runs are never pushed out
  by newer completed runs.
- Shows the provider label (`gitea` / `github`), the run number, the workflow
  name and either the current step or the final result.
- Click any row to open the run URL through `xdg-open`.
- Limits the number of visible pipelines in the widget settings.
- Shows a "gh and gt are required" message only when neither CLI is installed;
  if one of them is available, the other is silently ignored.

## Requirements

- Noctalia with support for `plugin_api = 55` (Noctalia 5.6+).
- `gh` (GitHub CLI) for GitHub Actions.
- `gt` (Gitea CLI) for Gitea Actions.
- `xdg-open` for opening pipeline links.

At least one of `gh` / `gt` must be installed; each CLI must already be
authenticated and configured (`gh auth login`, `gt auth login`).

## Installation

```bash
noctalia msg plugins enable shdwsl/action-status
noctalia msg desktop-widgets-edit
```

Select **Action Status → status**, place it on a monitor, and exit the editor
(`Escape` / **Done**).

## Settings

Plugin settings (under **Settings → Plugins → Action Status**):

| Key | Default | Description |
| --- | --- | --- |
| `refresh_seconds` | `15` | How often to re-read running pipelines, in seconds |
| `github_repos` | `[]` | GitHub repositories to watch, e.g. `shdwsl/umbriel-plugins` or `ghe.example.com/owner/repo` |
| `gitea_repos` | `[]` | Gitea repositories to watch, e.g. `shdwsl/gt-cli-widget` (uses `gt`'s default host) |

Desktop widget settings (in the desktop widget inspector):

| Key | Default | Description |
| --- | --- | --- |
| `show_completed` | `true` | Include recently finished pipelines with their result |
| `max_pipelines` | `5` | Maximum number of pipelines to show |
| `width` | `300` | Widget content width in logical pixels |
| `font_size` | `12` | Base font size |

Example plugin settings:

```toml
[plugin.action_status.settings]
refresh_seconds = 15
github_repos = ["shdwsl/umbriel-plugins"]
gitea_repos = ["shdwsl/gunterland", "shdwsl/knitty"]
```

## Testing and debugging

```bash
# Force a refresh
noctalia msg plugin shdwsl/action-status:status all refresh

# Log the current state
noctalia msg plugin shdwsl/action-status:status all status
```

Clicking a pipeline row opens its run page in the default browser.

## How data is read

1. `gh run list --json …` and `gt run list --json …` are run once per
   configured repository.
2. Running runs are always kept first; recently finished runs fill the
   remaining slots up to `max_pipelines` when **Show completed pipelines** is
   enabled.
3. The selected runs are sorted by `startedAt` / `started_at` (newest first).
4. For each running run, `gh run view <id> --json jobs` or
   `gt run view <id> --json jobs` is used to find the step currently in
   progress. For finished runs, the conclusion from the list output is shown
   instead (successful, failed, cancelled, skipped).

## Structure

```
plugin.toml        manifest and settings schema
desktop.luau       polling, parsing and rendering
translations/      en + ru
```

## License

MIT
