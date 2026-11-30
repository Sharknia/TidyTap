# TidyTap

[![Release](https://img.shields.io/github/v/release/Sharknia/TidyTap?include_prereleases&label=release)](https://github.com/Sharknia/TidyTap/releases)
[![Asset downloads](https://img.shields.io/github/downloads/Sharknia/TidyTap/total?label=asset%20downloads)](https://github.com/Sharknia/TidyTap/releases)
[![Languages](https://img.shields.io/badge/languages-%ED%95%9C%EA%B5%AD%EC%96%B4%20%2F%20English-2ea44f)](README.ko.md)
[![License: MIT](https://img.shields.io/badge/license-MIT-2ea44f.svg)](LICENSE)

Switch languages with Caps Lock, adjust your mouse wheel, use side buttons in Safari and Finder, cut files with `⌘X`, and reuse clipboard history. TidyTap is a free, open-source Mac app. Turn on the features you want and leave the rest off.

**[Download for Mac](https://github.com/Sharknia/TidyTap/releases/latest)** · [한국어](README.ko.md)

Starting in 0.4.0, you can edit pinned text directly in the clipboard window. The panel opens on recent history. Use `⌘1` and `⌘2` to switch tabs, and `⌘,` to open Settings. iCloud sync is off by default.

Apple silicon · macOS 15.1+ · English & Korean · [MIT license](LICENSE)

<p align="center">
  <img src="docs/images/settings-en.png" alt="TidyTap 0.1.4 settings in English, with separate switches for Caps Lock, Finder cut and paste, scrolling, and side buttons" width="420">
</p>

## What can it do?

| Feature | How it works |
| --- | --- |
| Caps Lock language switch | Switch between two input sources, such as English and Korean, instead of enabling Caps Lock. |
| Reverse mouse scrolling | Reverse vertical mouse scrolling. Your trackpad stays the same. |
| Wheel scroll amount | Adjust ordinary single wheel steps to scroll 1 to 10 lines. |
| Side buttons | Go back and forward in Safari and Finder. |
| Finder cut & paste | Press `⌘X`, open the destination folder, then press `⌘V` to move files. `⌘C` still copies. |
| Clipboard history | Set a shortcut, search copied text and images, and press `Enter` to paste. |

Clipboard history is off until you enable it and record a shortcut. Settings suggests `⌥V` but does not assign it. Text pastes without formatting by default; `Shift+Enter` uses the opposite style. Requesting a paste moves that history item to the top, even if pasting is interrupted. A short, non-interactive notice reports paste problems; reopen history to see the previous attempt. See the [validation scope](docs/CLIPBOARD_HISTORY_ACCEPTANCE_STATUS.md).

> **Closing the window or quitting with `⌘Q` keeps enabled input features and clipboard capture running. iCloud sync resumes when the app next runs after quitting.** To stop them, turn off all features in the app. [How to stop or uninstall](#stopping-or-uninstalling)

## Install

1. Under **Assets**, download the `.dmg` file from the [latest release](https://github.com/Sharknia/TidyTap/releases/latest).
2. Open the DMG, drag TidyTap into Applications, then open it from there.
3. Turn on the features you want. If the app asks for permission, use its permission button to allow Accessibility access for TidyTap.

Enable "Start at login" to use your settings after signing in. There is no Intel Mac build. TidyTap targets macOS 15.1 or later; testing has been on macOS 26.5.2.

## A few things to know

- Side buttons work only in the Safari or Finder window you are using.
- Finder cut & paste does not work on the desktop, in other file managers, or through context-menu paste. If you cancel a move, press `⌘X` again.
- If you also use an app like Scroll Reverser, turn off overlapping features in one of the apps.
- If VIA or another tool already remaps Caps Lock, leave TidyTap's Caps Lock feature off.
- There is no menu-bar icon. Open TidyTap from Applications to change your settings.

## Questions

<details>
<summary>Why does it need Accessibility access? Does it collect my input?</summary>

macOS requires Accessibility access to handle scrolling, side buttons, Finder shortcuts, and the clipboard history shortcut/paste. Caps Lock switching alone needs no permission. You do not need to add TidyTap separately to Input Monitoring. Clipboard reading is checked separately when you enable history.

TidyTap does not record or transmit keystrokes or mouse activity. It processes input on your Mac and keeps settings and restoration backups there too. There is no analytics.

Enabling clipboard history separately stores newly copied supported text and images on this Mac for a 7-day retention period, up to 1,000 items and 50 MiB total (10 MiB per item). Recopying identical content or using an item through history renews its 7-day period. Turning the feature off stops collection but keeps existing entries until they expire. Expired files are removed on the next copy, history open, or settings open; they may remain on disk while TidyTap is not running. Source-marked concealed, transient, or auto-generated clipboard items are skipped, but unmarked sensitive content may be stored. During first activation, macOS may allow one read of the current clipboard to check access; that content is not added to history.

Updater-enabled versions check a public GitHub feed for new releases; input and clipboard history are never sent with that request.

You can change the permission in System Settings → Privacy & Security → Accessibility.

</details>

<details>
<summary>Can I use other mice? Will it affect my trackpad?</summary>

TidyTap leaves your trackpad's scroll direction alone. It does not restrict mice by brand, but behavior can vary with how a mouse reports input. Fast wheel scrolling may move farther than your chosen line count. Horizontal scrolling is unchanged.

Compatibility depends on how your mouse reports input. See [compatibility notes](docs/TROUBLESHOOTING.md#device-compatibility).

</details>

<details>
<summary>How do I update? Can I install with Homebrew?</summary>

Version 0.1.4 and earlier need one manual DMG replacement to gain in-app updates. Starting with 0.2.0, TidyTap checks for new releases while its app process is running and offers **Check for Updates** in Settings. Installing an update requires your click. There is no official Homebrew installation.

</details>

## Stopping or uninstalling

1. In 0.3.0, turn iCloud sync off and confirm the paused state. A pausing or retry status means shutdown has not been confirmed.
2. To clear the active library, unpin each pinboard item, then use **Clear all history**. Clearing history preserves pins. Turn off the five input features, clipboard capture, and "Start at login" afterward.
3. Confirm input changes were applied and Caps Lock/language switching were restored, then quit and trash the app. App deletion alone does not remove local records. After all features and the Helper have stopped, you can delete `~/Library/Application Support/com.sharknia.TidyTap/` in Finder to remove account libraries and legacy records.

Local deletion does not establish deletion of iCloud server copies. Changes made while paused are eligible for transmission only after resuming; this version has no global reset for other accounts or unseen records. Actual server-deletion acceptance remains unverified.

**Deleting the app first will not automatically restore your settings.** If you see an error or features keep running, follow [the shutdown and restoration checks](docs/TROUBLESHOOTING.md#check-shutdown-and-restoration). There is no dedicated uninstaller.

## Need help?

Check the status message at the bottom of the app and its Accessibility permission first. If scrolling feels wrong, check whether another mouse app is adjusting it too.

If the [troubleshooting guide](docs/TROUBLESHOOTING.md) does not help, [report a bug](https://github.com/Sharknia/TidyTap/issues/new) with your macOS and app versions, mouse model, and steps to reproduce it. You can also email [zel@kakao.com](mailto:zel@kakao.com).

Build commands, tests, and implementation details are in [Development](docs/DEVELOPMENT.md).

## Clipboard library

Pins survive normal-history expiry and deletion. Unpinning keeps any valid recent-history entry. New local pins are limited to1,000 logical items/50MiB; pins already received from another Mac are preserved even if the merged library exceeds that budget.

Select a pinned text item and click **Edit content** to change it in the clipboard window. Editing formatted text saves it as plain text. If the window closes mid-edit, reopen it from another app and choose **Resume editing**. The draft is available while TidyTap is running and the library account stays the same.

Enabling iCloud sync sends supported clipboard history and pinboard changes to the same Apple account’s private CloudKit database. Off pauses this Mac’s sync; resuming also includes valid changes retained while paused. Accounts use separate local libraries. Two-Mac sync acceptance is still unverified. The updater itself never sends clipboard content to GitHub.
