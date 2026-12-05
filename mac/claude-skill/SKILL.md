---
name: ruled-live
description: See the handwritten work the user is doing right now in the Ruled notes app on their iPad. Use when they ask you to check, look at, mark or help with their work, working, notes, solution or "what I wrote", or say they're stuck on a problem they're writing out on the iPad.
argument-hint: "[session name, e.g. Math]"
---

# Ruled Live: the user's iPad, live

The Ruled app on the user's iPad sends notes to this Mac as they write. Each note is
shared with a *session*: a name the user picks, such as Math or CS, that stands for one
Claude Code session. Notes they keep offline never reach the Mac.

## 1. Find this session's notes

`~/RuledLive/sessions.json` lists every session with its latest note (`note`),
`currentPage`, `ipadState` and `receivedAt`. Pick the one this conversation follows:

1. A session the user named, when invoking this skill (`/ruled-live Math`) or anywhere
   in this conversation.
2. Otherwise the session whose name matches what this conversation is about (math
   problems: Math) or this project's folder name.
3. If there is only one session, that one.
4. If it's still unclear, ask once which session to read, then stick with it.

Say which session and note you're reading.

## 2. Read the page

The session's folder is `~/RuledLive/sessions/<name>/`:

- `note.json`: `title`, `currentPage` (the page on screen), `pageCount`, `pages`,
  `ipadState`, `receivedAt`.
- `current-page.png`: the page on screen. Start here.
- `page-001.png`, `page-002.png`, ...: every page, for work that runs across pages or
  an earlier page they mention.

## 3. Check it's current before judging it

Get the time with `date`; don't guess.

- `ipadState` "away" (they switched apps) or "closed": complete as of `receivedAt`.
- "stopped": sharing was turned off for the note; this is the last copy.
- "writing" with `receivedAt` more than 2 minutes old: the iPad stopped sending. Say the
  page may be out of date rather than treating it as current.
- `pagesStillArriving` lists pages that haven't arrived yet.

## 4. Help

Help the way they ask. When you point out a mistake, say where it is on the page
(which line, what is written there) so they can find it at a glance.

## If nothing is there

- In Ruled, the radio-waves button in a note's toolbar picks its session; a green dot
  means pages are getting through.
- On the Mac, `launchctl print gui/$(id -u)/app.ruled.live | grep state` should say
  running; the log is `~/Library/Logs/RuledLive.log`.
- The iPad and the Mac must be on the same Wi-Fi.
