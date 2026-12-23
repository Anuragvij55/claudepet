## ClaudePet for Windows

See and answer every Claude Code chat that needs you, without switching to it.

### Install

1. Download **ClaudePet.exe** below.
2. Move it somewhere it can stay, for example `%LOCALAPPDATA%\Programs\ClaudePet\ClaudePet.exe`.
3. Double-click it. Windows may say it protected your PC, because the app isn't code-signed: choose **More info → Run anyway**.

Windows 10 or 11, 64-bit. Nothing else to install.

### What happens on first run

- ClaudePet adds its hook to `%USERPROFILE%\.claude\settings.json`, so permission requests from chats started from now on reach it. Every other setting stays as it was; your file from before is kept as `settings.json.bak-claudepet`.
- It starts when you sign in to Windows.
- The panel appears in the top-right corner while a chat is open, and hides when none is.

Right-click the panel's header to minimise it, move it back to the corner, stop answering requests in ClaudePet (removes the hook) or stop it opening at login. Untick **Answer requests in ClaudePet** before deleting the exe.

### Using it

- A request slides in as a card: **Allow**, **Deny**, **Allow 1h** (this chat, for an hour), or the arrow to answer in the chat instead. Answering in the chat works too; the card goes away by itself.
- Drag the panel by its header to put it anywhere. The **–** button shrinks it to a pet bubble.
- **Skills** and **Connectors** tabs: click one to type it into your chat.
