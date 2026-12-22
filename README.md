# PulseBar

See and answer every Claude Code chat that needs you, without switching to it.

When several chats run at once, PulseBar shows which chat is asking, what it wants to do (the key words highlighted), and lets you **Allow** or **Deny** in one tap, on the Touch Bar and in a slim panel on the right edge of the screen. The panel never takes keyboard focus, so whatever you're typing keeps going.

- **Panel (right edge of the screen):** every open chat grouped into *Needs you*, *Working* and *Your turn*. Requests slide in as cards with Allow, Deny, Allow 1h, and a button to answer in the chat instead. Click a chat to open it.
- **Touch Bar:** the same requests full-width, with a pixel pet in the Control Strip, plus Chats, Skills and Connectors tabs while Claude is in front. Tapping a skill types `/skill-name` into the chat.
- **Allow 1h / 4h / until stopped:** approves every request from one chat while you're away. Kept in memory only, so quitting PulseBar turns it off and no chat can switch it on for itself.
- Risky commands (`rm`, `sudo`, `git push`, `--force`, connector actions that send or delete…) are highlighted in red.

## Requirements

- macOS 14 or later, Apple silicon
- Xcode or the Command Line Tools (`swiftc`)
- The Claude desktop app or Claude Code. A Touch Bar is optional; without one, only the panel shows.

## Build and run

```bash
./build.sh
```

It builds `PulseBar.app`, runs the self-check, signs it ad hoc, installs it to `~/Applications` and starts it.

## Answering requests from PulseBar

Add a `PermissionRequest` hook to `~/.claude/settings.json`:

```json
{
  "hooks": {
    "PermissionRequest": [
      {
        "matcher": "*",
        "hooks": [
          {
            "type": "command",
            "command": "~/Applications/PulseBar.app/Contents/MacOS/PulseBar --hook",
            "timeout": 600,
            "statusMessage": "Waiting for your answer in PulseBar"
          }
        ]
      }
    ]
  }
}
```

Chats started after this pick it up. Each request waits in PulseBar until you answer. If PulseBar isn't running, or nobody answers within 10 minutes, Claude shows its normal prompt. Questions and plan approvals always go to the chat.

The hook talks to the app over a Unix socket in `~/.pulsebar` (owner-only), and the hook only accepts an answer from the PulseBar app binary itself, so another program can't approve requests for you.

## Notes

- Typing skills and the `esc` key on the Touch Bar need Accessibility access (System Settings → Privacy & Security → Accessibility). Without it, a tapped skill is copied to the clipboard.
- Drag the panel by its header to put it anywhere; it stays there. The **–** button shrinks it to a pet bubble (click to open again). Right-click the header or bubble to move it back to the corner or quit.
- `PulseBar --dump` prints what it sees (chats, skills, connectors); `PulseBar --check` runs the self-check.
