# Parley

Push-to-talk for coding agents running in [Herdr](https://herdr.dev) terminals.
Hold a key, speak, and Parley types the transcript into the pi or Claude Code
session in the pane you have focused, then reads its reply back to you.

Parley is a macOS menu-bar app. It needs:

- **Herdr** with `hc` (herdr-core) on this Mac. Any machine Herdr is connected
  to works, so the agent may run on another box (`server/t24`).
- **An OpenAI-compatible speech server** with `/v1/audio/transcriptions`,
  `/v1/audio/speech` (WAV output) and `/v1/models`, e.g. llama-swap in front
  of an ASR and a TTS model.

## How a turn works

1. Hold the talk key (default **⌥Space**; hold-to-talk or press-to-toggle).
   With the mic kept open, the last 1.5 s before the key press are included,
   so first words are not clipped.
2. The recording goes to the speech server's transcription endpoint.
3. Parley sends `<si>transcript</si>` to the target terminal with `hc send`.
4. It polls the pane (`hc read`) for `<so>…</so>` blocks and speaks each new
   one through the speech server's TTS as it appears. The turn ends when the
   agent's turn counter has advanced and it is idle again.

Talking while it is thinking or speaking stops the playback and records a
new message; the agent keeps working and gets the message queued. **Stop
agent** in the menu interrupts it (`hc interrupt`).

### Voice and delivery

With a saved voice (Settings → Voice), the speech server keeps one sound for
every reply, and **Delivery direction** says how that voice speaks ("Speak
slowly, with a dry, laid-back drawl"); Parley sends it as the request's
`instructions`. An agent can direct one line itself with
`<so dir="excited, a little fast">…</so>`, which overrides the default for that
line. Breeze also performs short vocal events written inline in the text,
such as `(laugh)`, `(sigh)` or `(whispers)`, and pauses at `...`; Parley
passes the text through as is. Without a saved voice, the description in **Create a voice** is sent
instead and describes the voice itself.

### Voice personas

A saved voice can carry two of Breeze's custom fields (`metadata` on
`/v1/voices`; set them with `PATCH /v1/voices/<id>` or the web UI's VOICE
LIBRARY tab):

- `persona` — a sentence or two of character ("an earnest, slightly awkward
  math nerd; wry asides"). Parley sends it with every spoken message as
  `<si persona="…">…</si>`, so the agent can give its `<so>` lines that
  personality. It is sent only when the agent lacks it: the first message
  to a terminal, after a voice switch (`persona="none"` when the new voice
  has none), and after a new session. A session is marked by the terminal's
  `parley.session` label, which the agent's session-start hook restamps on
  startup, `/clear`, resume and (Claude Code) compaction. Without that hook,
  only the first message and voice switches carry it.
- `direction` — this voice's default delivery. It beats **Delivery
  direction** in Settings, so switching voices switches delivery too; an
  agent's `<so dir="…">` still wins for its line.

Parley caches each voice after the first lookup (2 s timeout) and refreshes
it in the background, so a slow TTS server never holds up a message.

### Which session it talks to

**Auto (default): the pane focused in Herdr.** Herdr does not publish focus
through `hc`, so Parley reads Herdr's view state
(`~/.config/herdr-app/view.json`: active space → selected tab → focused pane)
and maps the pane to its terminal through that machine's `herdr-app` layout
document (`doc.get` over `hc connect`). Auto mode only sends to a pane running
pi or Claude Code. It never falls back to another session, because a
dictated sentence typed into a shell would run as a command.

You can also pin one session in the menu.

### The `<si>` / `<so>` protocol

Agents mark the part of their reply that should be heard with `<so>` tags.
Everything outside the tags stays on screen only. To teach an agent the
protocol permanently, add this to its system prompt or instructions file
(`CLAUDE.md`, pi's `APPEND_SYSTEM.md`, …):

```text
User input wrapped in <si>...</si> is spoken/dictated input; treat its contents as the user's message.
Wrap only what text-to-speech should read aloud in <so>...</so>: short, plain, conversational
sentences, no markdown inside. Everything else (code, tables, paths, detail) goes outside the tags.
Optionally open a line with <so dir="a few words on delivery"> when tone matters.
If <si> carries a persona="…", let it shape the wording, inflection and personality of the
<so> lines only, and keep it until another arrives (persona="none" drops it). The content stays
about the work, and everything on screen is written as usual.
```

Without it, Parley adds a one-line reminder to its message whenever a session
has not yet answered in `<so>` tags. So agents started before the setup, or
on someone else's machine, still learn it.

### Exact replies from an end-of-turn hook (optional)

Reading the screen is lossy: wrapping, scrollback, and inline code shown
without its backticks. An agent harness can instead publish each voice turn's
reply as a herdr-core document named `parley-reply-<terminal>`, where
`<terminal>` is `$HC_TERMINAL_ID` (e.g. `t24`):

```json
{"prompt": "the <si> text", "blocks": ["spoken line", "..."], "directions": ["", "excited"], "done": true, "updated_ms": 0}
```

Write it with `doc.set` over `hc connect` at the end of the turn, e.g. from a
Claude Code `Stop` hook that reads the transcript. Parley polls the
document on the agent's machine, speaks any blocks the screen read missed, and
ends the turn as soon as `done` is true. A terminal that has published one
never gets the protocol reminder. Without a hook, the screen read still works.

Spoken replies work best as: a short `<so>` acknowledgement first (heard
within about half a second while the agent works), then a `<so>` result at
the end.

### Permission prompts

An agent may stop mid-turn on a permission prompt ("Run this command?")
instead of replying. Herdr then reports the terminal's status as
`blocked`. When the agent's hook also publishes the prompt (contract
below), Parley — during that voice turn — speaks a prompt of the form
"Pi wants to stop container 101. Approve or deny?", using the hook's
plain `summary` (without one it falls back to the command, shortened;
the reason is never read aloud), and shows the full
command and reason in the menu with **Approve** / **Deny** buttons.

The next push-to-talk recording is then an answer, not a message, and is
never sent to the agent as text. Matching is by keyword, not exact phrase:
approve words (`approve`, `approved`) count only when nothing denies or
negates them, and deny words (`deny`, `denied`, `no`, `reject`, `cancel`)
count only when no approve word is present; Parley's own "Approve or
deny?" echoing back through the microphone is ignored. Anything ambiguous
prompts "Say approve or deny" and Parley keeps waiting.
The answer is sent as keystrokes (`hc keys`): approve presses `enter`
for pi (its dialog defaults to Yes) or `1` for Claude; deny presses
`escape` for both. The turn then continues and its reply is spoken as
usual. If the prompt is answered at the terminal instead, Parley drops
the waiting state silently.

**Allow spoken approval** (Settings → General, on by default) gates
spoken approval only: when off, a spoken "approve" is refused with
"Approve with the button in the menu", a spoken "deny" still works,
and the buttons always work. Destructive asks (delete, destroy, stop a
guest, take down a stack, …) always need the button, even when spoken
approval is on. Before sending the answer keys, Parley re-checks the
terminal is still blocked on the same prompt, so an answer given at the
terminal first never gets keystrokes sent into the agent's prompt.

A hook publishes the prompt as a herdr-core document named
`parley-ask-<terminal>` on the agent's machine, read with `doc.get`
exactly like the reply doc above:

```json
{"id": "unique string", "harness": "pi", "tool": "bash", "command": "the command or a summary", "reason": "why it asks, may be empty", "summary": "delete build", "updated_ms": 0}
```

The ask is live only while the terminal's status is `blocked`, and an
ask whose `id` Parley has already handled is ignored.

## Permissions

| Permission | Why | When |
|---|---|---|
| Microphone | recording | always |
| Local Network | reaching a speech server on your LAN | first request (the first call fails while the prompt is open) |
| Accessibility | only for a **lone-modifier** hotkey such as Right ⌃ | key combos use Carbon hot keys and need nothing |
| Input Monitoring | Escape to cancel a take | key-down events are withheld from taps and monitors without it, even with Accessibility granted |

The orange microphone indicator in the menu bar is macOS's, shown whenever
the mic is open. **Keep mic open** controls that: *While Herdr is in front*
(default) keeps pre-roll where you talk to agents and closes the mic
elsewhere; *Always* or *Only while the key is held* are the other options.

## Build

Command Line Tools are enough; Xcode is not needed. The CLT toolchain lacks
the SwiftUI macro plugin, so the code avoids `@State` and other macros.

```bash
./build.sh                                  # on the Mac: build, sign ad hoc, install ~/Applications/Parley.app
scripts/remote-build.sh user@mac-host       # from Linux: rsync the tree to ~/parley-build and build there
```

Each ad-hoc build has a new signature, so macOS drops an Accessibility grant
on rebuild. This only matters for lone-modifier hotkeys.

Log: `~/Library/Logs/Parley/parley.log`. It records the targets found, the
focused terminal, and each leg of a turn.
