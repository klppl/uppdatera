<p align="center">
  <img src="docs/images/icon.png" width="128" height="128" alt="Uppdatera icon">
</p>

<h1 align="center">Uppdatera</h1>

<p align="center">
  <strong>Every app on your Mac, up to date. One click, nothing to babysit.</strong><br>
  Free and open source · macOS 14 or later
</p>

<p align="center">
  <a href="https://github.com/klppl/uppdatera/releases/latest/download/Uppdatera.dmg"><strong>Download Uppdatera</strong></a>
  &nbsp;·&nbsp;
  <a href="https://klppl.github.io/uppdatera/">Website</a>
  &nbsp;·&nbsp;
  <a href="https://github.com/klppl/uppdatera/releases">Release notes</a>
</p>

<p align="center">
  <img src="docs/images/updates.png" alt="Uppdatera showing seven app updates and sixteen package updates, with GitHub Desktop's release notes open beside the list">
</p>

Most Mac apps update themselves only when you open them, and each one does it a little differently. Uppdatera checks them all at once and puts every update in one list. You see what changed, then update one app or all of them.

## What you get

**One list for everything.** Apps from the web, from the App Store and from Homebrew, plus the tools you installed with Homebrew, npm, Go, Cargo, pipx and others. Each row shows the version you have, the new one, and when it came out. Major upgrades are marked.

**Read before you update.** When the developer publishes release notes, they open beside the list, so you know what changed before anything is installed.

**Updates you can trust.** Uppdatera installs a download only when Apple has notarized it and it's signed by the same developer as the copy you already have. If anything doesn't match, nothing is changed.

**Nothing lost.** If an app is open, Uppdatera asks before quitting it and reopens it afterwards. You can cancel an update right up until the app is closed. The old version goes to the Trash, and for apps Uppdatera installed itself, **Revert** puts it back in one click.

**Quiet until it matters.** Uppdatera checks on a schedule, even when its window is closed. It tells you about each update once, and the notification has an **Update All** button. It sits in the menu bar.

**Your call, per app.** Skip a version, pin an app where it is, hold it at its current major version, or ignore it. You can also uninstall apps together with the files they leave behind.

<p align="center">
  <img src="docs/images/library.png" alt="The Applications view, grouped into Updates Available and Up to Date">
</p>

## Good to know

- **No account, no tracking.** Uppdatera talks only to the places your apps publish their updates, and to GitHub for its own updates and shared app rules.
- **App Store apps** update through the App Store. With the free [mas](https://github.com/mas-cli/mas) tool installed, Uppdatera can install them itself.
- **Apps installed with Homebrew** stay managed by Homebrew, so the two never disagree.
- **An app it can't find?** It's listed under *No Update Source*. Right-click it and choose *Report a Problem*, and a rule for it reaches everyone without a new release.
- **Keyboard friendly.** ⌘R checks, ⇧⌘U updates everything, and Return updates the selected apps.

<p align="center">
  <img src="docs/images/packages.png" alt="The Packages view listing Homebrew formula updates">
</p>

## Get it

[Download Uppdatera.dmg](https://github.com/klppl/uppdatera/releases/latest/download/Uppdatera.dmg), open it, and drag Uppdatera to Applications. It updates itself from then on.

The first time an update replaces an app, macOS asks you to allow Uppdatera under **Privacy & Security → App Management**. That one switch is all it needs.

## Help and feedback

Something wrong with an app? Right-click it and choose *Report a Problem*. The issue arrives with the details already filled in. You can also [open an issue](https://github.com/klppl/uppdatera/issues).

Curious how it works, or want to build it yourself? See **[How Uppdatera works](TECHNICAL.md)**. To add support for an app, see [CONTRIBUTING.md](CONTRIBUTING.md).

## License

[The Lagom License](LICENSE). Not too much, not too little.
