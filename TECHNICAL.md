# How Uppdatera works

The technical side of Uppdatera: where it looks for updates, what it checks before installing, where it keeps its data, and how to build and release it. For what it does and how to get it, see the [README](README.md).

## Finding updates

Each app in `/Applications` and `~/Applications` (one folder level deep) is checked against the first source that gives an answer:

1. **A rule** for the app's bundle id, if there is one. Rules come from three layers, each overriding the one before:
   - built into the app;
   - the community file [`rules/rules.json`](rules/rules.json), fetched by every copy, so a fix reaches everyone without a release;
   - your own `rules.json`, opened from Settings → Your Rules.

   Community rules can't make Uppdatera force-quit an app; only built-in rules and yours can.
2. **The App Store**, for apps installed from it. App Store copies are only ever compared with the App Store.
3. **The app's Sparkle feed**: `SUFeedURL` in its Info.plist. Beta channels are skipped, as are items this Mac can't run (minimum and maximum macOS version, Apple silicon–only builds), and delta updates are never used as the download.
4. **What the app carries inside itself**, when nothing above answered:
   - an electron-updater config (`Contents/Resources/app-update.yml`), read as GitHub releases or the vendor's `latest-mac.yml`;
   - a Sparkle feed address compiled into the executable. It's used only when it's clearly the stable channel for this Mac's chip; Uppdatera doesn't guess between channels.
5. **Homebrew's cask catalogue**, matched by app name. A cask that offers a beta is never offered to someone on a stable release.

How versions are compared:

- Sparkle feeds are compared by build number, as Sparkle itself does.
- Plain build numbers always compare with each other.
- Numbering schemes that can't be compared (`2024.10` against `3.2`) are reported as such, never treated as newer.
- Pre-releases written out with a space (`2.0 Beta 3`) count as pre-releases.

When a source can't be reached, the app shows as *Couldn't check* and keeps its last good result; it doesn't move to *No Update Source*. Every source tried and what it answered is in the app's **Check Log** (right-click → Show Check Log).

## Installing

Before anything on disk changes, the download must pass three checks:

- **`codesign --verify --deep --strict`**: the signature is valid.
- **`spctl --assess`**: Apple has notarized it.
- **The same Team ID as the installed copy.** A download signed by someone else is refused.

Installer packages (`.pkg`) must also be signed with a Developer ID Installer certificate, notarized, and from the same team before Installer.app is asked to open them.

Then:

1. The new copy is staged next to the app, on the same volume.
2. If the app is open, Uppdatera asks first, quits it and waits up to 30 seconds for it to close. Apps get the chance to ask about unsaved work.
3. The swap is atomic (`renamex_np` with `RENAME_SWAP`). The old copy goes to the Trash. If there's no Trash on that volume, it goes to `~/Library/Application Support/Uppdatera/Previous Versions`. It is never deleted outright.
4. The app is reopened if it was running, **including when the update failed**.

Cancelling works until the app is quit. From then on the install always runs to the end, so an app is never left half replaced.

Apps owned by another account need one administrator password prompt. The new copy is copied in first; the old one moves out only after that, and is moved back if the last step fails. No helper keeps running as root.

**Revert** (Recently Updated) puts back the copy an update replaced, as long as it's still in the Trash. It goes through the same checks and the same swap. The version you leave goes to the Trash and is skipped, so it isn't offered again right away.

App Store apps update with [`mas`](https://github.com/mas-cli/mas) when it's installed; otherwise the App Store opens. Apps installed with Homebrew update with `brew upgrade --cask`.

## Packages

With package checks on, Uppdatera also lists outdated packages from these managers, when they're installed:

| Homebrew formulae | npm | pnpm | bun | Go | Cargo | uv | pipx | RubyGems |
|---|---|---|---|---|---|---|---|---|

Each is updated with its own upgrade command; the package's details pane shows it, with a Copy button.

## Background, notifications and privacy

- **While the window is open**, Uppdatera checks on the schedule you pick and looks at installed versions every five minutes, so an update finished elsewhere drops off the list.
- **With "Check in the background" on**, a launch agent runs `Uppdatera --background-check` while the app is closed.
- **Notifications** mention each update once. The list of what has been announced is shared between the app and the agent, so you never hear about the same update twice.
- **Network:** Uppdatera contacts only the update sources it checks, plus GitHub for community rules and its own updates. There are no analytics and no account.

GitHub allows 60 anonymous API requests an hour. A token with no scopes raises that to 5,000. Uppdatera uses, in this order:

1. a token saved in Settings → GitHub (stored in the Keychain);
2. `GITHUB_TOKEN`;
3. the `gh` CLI's login.

## Where things live

| What | Where |
|---|---|
| Settings | `defaults read app.uppdatera.Uppdatera` |
| Results, history, preferences, your rules | `~/Library/Application Support/Uppdatera/` |
| Community rules and the Homebrew catalogue (cache) | `~/Library/Caches/Uppdatera/` |
| Background agent | `app.uppdatera.Uppdatera.agent`, registered with `SMAppService` |

## Command line

The app binary also runs without a window:

```bash
U=/Applications/Uppdatera.app/Contents/MacOS/Uppdatera
$U --check [--verbose]                # check every app, print the result
$U --check --packages                # also list package updates
$U --test-rule com.vendor.App [1.0]   # run one app's rule as if 1.0 were installed
$U --check --rules my-rules.json      # try extra rules on top of the others
$U --validate-rules rules.json [--live]
$U --install com.vendor.App           # update one app
$U --uninstall com.vendor.App [--dry-run]
$U --github-status                    # which token is in use, requests left
```

## Building

Needs macOS 14 and Xcode with Swift 5.10 or later.

```bash
swift test                                 # unit tests
./scripts/build-app.sh && open build/Uppdatera.app
```

`build-app.sh` makes a universal app bundle in `build/`, signed ad hoc unless you set:

- `SIGN_IDENTITY="Developer ID Application: …"` to sign it properly.
- `REPO=owner/name` for the issue links, community rules and self-update source.
- `VERSION` and `BUILD` for the version numbers.

`./scripts/sync-rules.sh` copies `rules/rules.json` into the built-in rules. CI fails if they differ.

## Releasing

```bash
./scripts/release.sh 1.2.0
```

This builds and signs the app, packs `Uppdatera.dmg`, notarizes and staples it, tags `v1.2.0` and publishes a GitHub release. Every copy then updates itself from `releases/latest/download/Uppdatera.dmg`.

It needs, once:

- a Developer ID Application certificate;
- notarization credentials saved with `xcrun notarytool store-credentials uppdatera`;
- a signed-in `gh`.

## Contributing

The most useful contribution is a rule for an app Uppdatera can't check yet. See [CONTRIBUTING.md](CONTRIBUTING.md).
