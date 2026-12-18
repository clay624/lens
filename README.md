# Lens

**Claude in your Meta Ray-Ban glasses, with the safety rails put back on.**

Talk to Claude through your Meta Ray-Ban glasses (or iPhone camera). Claude sees what you see, answers out loud, and can use your Claude Code tools. Anything that would change something asks you first, on the glasses.

Built from [VisionClaude](https://github.com/mrdulasolutions/visionclaude) (MIT, see `LICENSE.upstream`), rebuilt for safety.

## What changed vs. the original

| | Original | Lens |
|---|---|---|
| Phone ↔ Mac link | Plain Wi-Fi, readable by anyone on the network | Encrypted (TLS), phone checks the Mac's fingerprint every time |
| Getting the key | **Anyone on the Wi-Fi could fetch it** (`/token` trusted a header the attacker controls) | One-time 8-digit code via QR, 5 minutes, 5 wrong tries kills it |
| Keys | One shared key, also sent in the URL | Each phone gets its own key, stored only as a hash, removable from the dashboard |
| Approvals | "Hands-free" = all approvals turned off | Claude Code's approval prompts go to your glasses: say "approve" or "deny" |
| Bypass mode | Recommended | Blocked in this workspace's settings |
| Other open doors | Unauthenticated file downloads, iMessage sending endpoint, key changes over Wi-Fi, CORS `*` | Removed. Dashboard is this-Mac-only with rebinding/cross-site checks |
| Camera frames | Kept forever | Deleted after 10 minutes |
| Images with text | Could be read as instructions | Claude is told camera content is untrusted |
| Flooding | No limits | Rate limits and size limits |
| Secrets on phone | UserDefaults (plain) | Keychain |
| Meta app ID | Original author's | Developer Mode (yours) |
| Log | None | `~/.lens/audit.jsonl` (text only) |

## What you can do with it

- **"What am I looking at?"** Claude sees through the glasses camera and answers out loud.
- **Approve by voice.** When Claude wants to run something on your Mac, the request shows up on your glasses and phone. Say "approve" or "deny".
- **"Remember this."** Saves a note plus the current photo to `~/Documents/Lens Notes`.
- **Walkthrough mode.** Walk a room, talk through what you see, get a written report with photos.
- **Ad shoot mode.** Logs each take as keep, redo or maybe, flags bad lighting, framing or background, and hands you a best-takes list at the end.
- **Meeting mode.** Your speech is saved as notes instead of being sent to Claude. Ask "Lens, what did we decide?" and it answers from the notes only.
- **Privacy pause.** One tap kills the camera. Claude is told the camera is off and won't ask you to turn it back on.

## Setup (Mac)

```bash
./setup.sh      # once
./lens          # every time
```

See `setup.sh` output for the 4 iPhone steps. You need a Mac with Xcode, an iPhone, and Claude Code signed in. Meta Ray-Bans are optional: without them it uses the iPhone camera.

## License

MIT. Lens changes © Clay Humbyrd; original VisionClaude code © MR Dula Solutions (`LICENSE.upstream`). Not affiliated with Meta or Anthropic.

## Tests

```bash
cd bridge && bun test     # 32 tests: pairing, pinning, approvals, limits, revoke, privacy pause, meeting notes
```
