# Installing Slate #

## Permissions ##

Slate needs permission to control the windows of other apps. On first launch it tells you what to do and opens the right pane in System Settings > Privacy & Security. The pane's name depends on the macOS version:

| macOS | Pane |
|---|---|
| 26 | Accessibility |
| 27.0 to 27.2 | Device Control and Data Access |
| 27.3 and later | System & App Protection Override |

On macOS 27.3 and later, macOS doesn't add Slate to the list by itself:

1. Click **+** and choose Slate under **Recently Requested**. If it isn't there, click **Choose App…** and select it in your Applications folder. Sometimes macOS skips the menu and opens the file dialog right away; select Slate there.
2. Click **Override System Protections**.
3. Click **OK** on each item, then **Allow System & App Protection Override**, and confirm with your password or Touch ID.

Slate relaunches as soon as it has access. While Slate controls other apps, macOS shows an indicator in the menu bar and a Live Activity. You can turn off the Live Activity with the info button next to Slate in the list.

### Allowing only some apps ###

You can click **Choose Apps** in step 2 instead, to let Slate control only some apps. Slate then works with these limits:

- Window hotkeys only work in the apps you chose. In any other app they beep. Hotkeys bound to a JavaScript function still run it, with `null` as the window, and only beep if it uses the window without checking for `null`.
- Hints, layouts, snapshots and directional `focus` skip the windows of all other apps, and [window events](https://github.com/dominikstraub/slate/wiki/Events#wiki-window-related) and `appOpened` don't fire for them. If you allow another app later, relaunch Slate to get its window events.
- Bindings to cmd-tab and cmd-shift-tab don't work.
- New entries start as **Ask First**, which only gives Slate access until the next day. Set them to **Always**.

To switch to full access later, remove Slate from the list and add it again with **Override System Protections**. Relaunch Slate if it doesn't relaunch by itself.

### Replacing another version ###

If you previously had another version of Slate installed (e.g. the original version, or a different build), you may need to remove the old Slate entry from the list before adding the new one.

## Homebrew ##

Install via Homebrew:

```console
$ brew install dominikstraub/tap/slate
```

To update to a newer version:

```console
$ brew update
$ brew upgrade dominikstraub/tap/slate
```

## Updates ##

Slate checks GitHub once a day and shows a new release at the top of its menu, unless you turn that off with [`checkForUpdates`](directive-config.md#checkForUpdates). If the menu says **Relaunch to Finish Update**, the new version is installed but the old one is still running.

## Manual Install ##

Download the latest DMG from the [Releases](https://github.com/dominikstraub/slate/releases/latest) page, open it, and drag Slate to your Applications folder.

## Build from Source ##

1. Install Xcode 27.3 or later (requires macOS 26.6 or later).
2. In the terminal, run: `git clone https://github.com/dominikstraub/slate.git ~/Developer/Slate`.
3. Open `~/Developer/Slate/Slate.xcodeproj` with Xcode.
4. Go to **Product** → **Archive** and wait a minute.
5. Once the Archive Organizer pops up, choose the most recently created Slate export. (It should be selected by default.)
6. Click **Export** (on the right).
7. Select **Export as a Mac Application** and click **Next**.
8. Choose where you want to save Slate.app.
9. Run Slate by opening the Finder to where you saved it and double clicking `Slate.app`.
