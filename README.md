# ClaudePet

See and answer every Claude Code chat that needs you, without switching to it. Works on **Mac** and **Windows**.

When several chats run at once, ClaudePet shows which chat is asking, what it wants to do (the key words highlighted), and lets you **Allow** or **Deny** in one click, in a slim floating panel, and on the Touch Bar if your Mac has one. The panel never takes keyboard focus, so whatever you're typing keeps going. The one exception is its search box, and only while you type in it.

- **Panel:** requests slide in at the top as cards with Allow, Deny, Allow 1h, and a button to answer in the chat instead. Below them, three tabs:
  - **Chats:** every open chat, grouped into *Working* and *Your turn*. Click one to open it.
  - **Skills:** every installed skill, the ones your chats use first. Click one to type `/skill-name` into your chat.
  - **Connectors:** your connected tools.

  A search box under the tabs filters the open tab, so a finished chat far down the list is a few letters away. Esc clears it; Esc again gives the keyboard back to your chat.
- **A pixel pet** that walks while chats work, bounces when one needs you, and wears sunglasses while auto-allow is on.
- **Touch Bar (Macs that have one):** the same requests full-width, with the ones you can Allow or Deny shown first, the pet in the Control Strip, and Chats, Skills and Connectors strips while Claude is in front.
- **Stays out of the way:** drag the panel anywhere, minimise it to a pet bubble, and it hides itself when no chat is open. Opens at login by default.
- **Allow 1h / 4h / until stopped:** approves every request from one chat while you're away. Kept in memory only, so quitting ClaudePet turns it off and no chat can switch it on for itself.
- Risky commands (`rm`, `sudo`, `git push`, `Remove-Item`, `--force`, connector actions that send or delete…) are highlighted in red.

## Mac

Requirements: macOS 14 or later on Apple silicon, and Xcode or the Command Line Tools (`swiftc`). A Touch Bar is optional: ClaudePet checks for one and uses only the panel when there isn't one.

```bash
./build.sh
```

It builds `ClaudePet.app`, runs the self-check, signs it ad hoc, installs it to `~/Applications` and starts it.

- Typing skills and the `esc` key on the Touch Bar need Accessibility access (System Settings → Privacy & Security → Accessibility). Without it, a clicked skill is copied to the clipboard.
- To keep ClaudePet off a Touch Bar you have: `defaults write dev.claudepet.app TouchBar -bool false`, then restart ClaudePet.
- `ClaudePet --dump` prints what it sees (chats, skills, connectors); `ClaudePet --check` runs the self-check.

## Windows

Requirements: Windows 10 or 11 (64-bit). Nothing else to install.

1. Download `ClaudePet.exe` from the repo's **Releases** page.
2. Put it somewhere it can stay, for example `%LOCALAPPDATA%\Programs\ClaudePet\ClaudePet.exe`, and double-click it.

Windows may warn that the app is from an unknown publisher, because it isn't code-signed. Choose **More info → Run anyway**.

To build it yourself (needs the .NET 10 SDK):

```bash
dotnet publish windows/ClaudePet.csproj -c Release -o out
```

- Your choices and the panel's position are kept in `%APPDATA%\ClaudePet\prefs.json`; errors, if any, in `errors.log` next to it.
- To publish a new version, push a tag such as `v1.0.1`: the **Windows** workflow builds `ClaudePet.exe`, runs the self-check and attaches it to a new release.
- `dotnet run --project windows/check` runs the platform-independent self-check on any OS; `ClaudePet.exe --check` runs all of it on Windows.

## Answering requests from ClaudePet

There's nothing to set up. On launch, ClaudePet adds a `PermissionRequest` hook to `~/.claude/settings.json` (`%USERPROFILE%\.claude\settings.json` on Windows), and fixes its path if you move the app. Every other setting stays as it was, and your file from before is kept as `settings.json.bak-claudepet`. To stop it, right-click the panel's header and untick **Answer requests in ClaudePet**: the hook is taken out and Claude asks in the chat again. Untick that before deleting the app.

If your settings file can't be read, the panel says so. Then add this by hand:

```json
{
  "hooks": {
    "PermissionRequest": [
      {
        "matcher": "*",
        "hooks": [
          {
            "type": "command",
            "command": "~/Applications/ClaudePet.app/Contents/MacOS/ClaudePet --hook",
            "timeout": 86400,
            "statusMessage": "Waiting for your answer in ClaudePet"
          }
        ]
      }
    ]
  }
}
```

On Windows, use the full path to the exe with the argument on its own, so no shell has to read the path: `"command": "C:\\Users\\you\\AppData\\Local\\Programs\\ClaudePet\\ClaudePet.exe", "args": ["--hook"]`.

Chats started after this pick it up. Each request waits in ClaudePet, with Allow and Deny, until you answer it there or in the chat, for up to a day. If ClaudePet isn't running, Claude shows its normal prompt. Questions and plan approvals always go to the chat.

The hook talks to the app over a Unix socket in `~/.claudepet` on Mac and a named pipe on Windows, both limited to your user account. The hook only accepts an answer from the ClaudePet app itself, and the app only accepts requests from its own hook, so another program can't approve requests for you.
