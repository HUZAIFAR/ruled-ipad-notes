#!/usr/bin/python3
"""Ruled Live receiver.

Lets the Ruled app on your iPad send the note you are writing to this Mac, so
Claude Code can read it while you work. It needs only the Python that comes
with macOS:

    /usr/bin/python3 ruled_live.py

In Ruled you share each note with one of your Claude Code sessions on this
Mac, or keep it offline. The note shared with a session is in
~/RuledLive/sessions/<session title> [<id>]/:

    current-page.png   the page on screen
    page-001.png ...   every page of the note
    note.json          title, page count, the page on screen, when it arrived

~/RuledLive/sessions.json maps each Claude session's id to its folder, and
every shared note keeps a folder in ~/RuledLive/notes/.
The first time an iPad connects, this Mac asks you to allow it.
"""

import argparse
import ctypes
import datetime
import fcntl
import hashlib
import hmac
import json
import os
import re
import secrets
import signal
import socket
import socketserver
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unicodedata
import uuid

SERVICE_TYPE = "_ruledlive._tcp"
PROTOCOL = 1
DEFAULT_DIR = "~/RuledLive"

MAX_HEADER = 64 * 1024
MAX_PAYLOAD = 25 * 1024 * 1024
MAX_PAGES = 500
MAX_CONNECTIONS = 16
IDLE_TIMEOUT = 60
DIALOG_SECONDS = 120
DENY_COOLDOWN = 30

PNG_MAGIC = b"\x89PNG\r\n\x1a\n"
PAPER_STYLES = ("lined", "blank", "grid")
IPAD_STATES = ("writing", "away", "closed", "stopped")
HEX = re.compile(r"^[0-9a-f]{1,64}$")
TOKEN = re.compile(r"^[0-9a-f]{64}$")
TIMESTAMP = re.compile(r"^[0-9TZ:.+\- ]{10,40}$")
PAGE_FILE = re.compile(r"^page-(\d{3})\.png$")
SAFE_PUNCTUATION = set(" -_'’.,()&+#!?")

README = """# Ruled Live

Pages from the Ruled app on the iPad, sent to this Mac while they are being written.

## Where to look

In Ruled each note is shared with one Claude Code session on this Mac, or kept
offline (never sent).

- `sessions.json` lists, by Claude session id, the note shared with each session:
  its `folder`, `note` title, `currentPage`, `ipadState` and `receivedAt`.
- `sessions/<session title> [<id>]/` is that note (a link into `notes/`):
  - `current-page.png` is the page on screen. Start here.
  - `page-001.png`, `page-002.png`, ... are every page of the note.
  - `note.json` has the title, `session`, `pageCount`, `currentPage`, `pages` (with
    when each arrived), `ipadState` and `receivedAt`.
- `live/` is the note used most recently, whatever its session.
- `notes/` keeps every note that has been shared, one folder each.

## Is it up to date?

`receivedAt` is when this Mac last heard from the iPad about that note.

- `ipadState` "away" (Ruled went to the background) or "closed" (the note was closed):
  the pages are complete as of `receivedAt`.
- `ipadState` "stopped": sharing was turned off for the note. This is the last copy;
  it won't change.
- `ipadState` "writing": Ruled is open and checks in about once a minute, so a
  `receivedAt` more than 2 minutes old means the iPad has stopped sending. Say so
  rather than treating the page as current.
- `pagesStillArriving` lists pages that have not arrived yet.
"""

_log_lock = threading.Lock()


def log(message):
    stamp = datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    with _log_lock:
        sys.stderr.write("%s  %s\n" % (stamp, message))
        sys.stderr.flush()


def now_iso():
    return datetime.datetime.now().astimezone().isoformat(timespec="seconds")


def page_file(index):
    return "page-%03d.png" % index


def is_int(value):
    return isinstance(value, int) and not isinstance(value, bool)


def canonical_uuid(value):
    if not isinstance(value, str) or len(value) > 64:
        return None
    try:
        return str(uuid.UUID(value))
    except ValueError:
        return None


def clean_name(value, limit):
    """Letters, numbers and a little punctuation: safe in folder names and dialogs."""
    if not isinstance(value, str):
        return ""
    value = unicodedata.normalize("NFC", value[:500])
    kept = [ch if unicodedata.category(ch)[0] in "LNM" or ch in SAFE_PUNCTUATION else " " for ch in value]
    return " ".join("".join(kept).split())[:limit].strip()


def clean_title(value):
    """The note's title as written, minus control characters."""
    if not isinstance(value, str):
        return "Untitled"
    text = "".join(ch for ch in value[:200] if unicodedata.category(ch)[0] != "C")
    return " ".join(text.split()) or "Untitled"


def display_address(address):
    return address[7:] if address.startswith("::ffff:") else address


def write_atomic(path, data):
    """Readers see the old file or the new one, never half of one."""
    fd, temp = tempfile.mkstemp(prefix=".incoming-", dir=os.path.dirname(path))
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(data)
        os.replace(temp, path)
    except BaseException:
        try:
            os.unlink(temp)
        except OSError:
            pass
        raise


def computer_name():
    try:
        result = subprocess.run(["/usr/sbin/scutil", "--get", "ComputerName"],
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                universal_newlines=True, timeout=5)
        if result.stdout.strip():
            return result.stdout.strip()
    except (OSError, subprocess.SubprocessError):
        pass
    return socket.gethostname().split(".")[0]


# ---------------------------------------------------------------------------
# Claude Code sessions on this Mac, for the iPad's "Share this note with" list

CLAUDE_PROJECTS = os.path.expanduser("~/.claude/projects")
TEMP_FOLDERS = ("/private/tmp/", "/tmp/", "/private/var/folders/", "/var/folders/")


def _tail_lines(path, max_bytes):
    """Whole lines from the end of a file, newest first, and whether that was all of it."""
    with open(path, "rb") as handle:
        handle.seek(0, os.SEEK_END)
        size = handle.tell()
        start = max(0, size - max_bytes)
        handle.seek(start)
        data = handle.read()
    lines = data.split(b"\n")
    if start > 0:
        lines = lines[1:]  # cut off mid-line
    return reversed(lines), start == 0


def _session_details(path):
    """A transcript's latest title and its working folder, read from its end."""
    title = cwd = None
    for max_bytes in (256 * 1024, 4 * 1024 * 1024):
        lines, whole = _tail_lines(path, max_bytes)
        for raw in lines:
            if not raw.strip() or (cwd is not None and b'"custom-title"' not in raw):
                continue
            try:
                entry = json.loads(raw)
            except ValueError:
                continue
            if not isinstance(entry, dict):
                continue
            if cwd is None and isinstance(entry.get("cwd"), str):
                cwd = entry["cwd"]
            if title is None and entry.get("type") == "custom-title" and isinstance(entry.get("customTitle"), str):
                title = entry["customTitle"]
            if title is not None and cwd is not None:
                return title, cwd
        if whole:
            break
    return title, cwd


def recent_claude_sessions(limit=25, days=30):
    """The user's Claude Code sessions, most recently active first."""
    cutoff = time.time() - days * 86400
    found = []
    try:
        projects = os.listdir(CLAUDE_PROJECTS)
    except OSError:
        return []
    for project in projects:
        folder = os.path.join(CLAUDE_PROJECTS, project)
        try:
            names = os.listdir(folder)
        except OSError:
            continue
        for name in names:
            session_id = canonical_uuid(name[:-6]) if name.endswith(".jsonl") else None
            if session_id is None:
                continue
            path = os.path.join(folder, name)
            try:
                mtime = os.path.getmtime(path)
            except OSError:
                continue
            if mtime >= cutoff:
                found.append((mtime, session_id, path))
    found.sort(reverse=True)
    sessions = []
    for mtime, session_id, path in found:
        try:
            title, cwd = _session_details(path)
        except OSError:
            continue
        if cwd and cwd.startswith(TEMP_FOLDERS):
            continue  # throwaway sessions
        project = os.path.basename(cwd.rstrip("/")) if cwd else ""
        sessions.append({
            "id": session_id,
            "title": (clean_title(title) if title else project or "Untitled session")[:80],
            "project": project[:60],
            "lastActive": datetime.datetime.fromtimestamp(mtime).astimezone().isoformat(timespec="seconds"),
        })
        if len(sessions) >= limit:
            break
    return sessions


# ---------------------------------------------------------------------------
# Where pages are kept


class Library:
    """The output folder (default ~/RuledLive)."""

    def __init__(self, root):
        self.root = root
        self.notes = os.path.join(root, "notes")
        self.sessions = os.path.join(root, "sessions")
        self.private = os.path.join(root, ".ruled-live")
        self.states = os.path.join(self.private, "state")
        self.lock = threading.RLock()
        for path in (self.root, self.notes, self.sessions, self.private, self.states):
            os.makedirs(path, exist_ok=True)
        os.chmod(self.root, 0o700)
        os.chmod(self.private, 0o700)
        write_atomic(os.path.join(self.root, "README.md"), README.encode("utf-8"))

    # Note folders are named "<title> [<first 8 characters of the note id>]".

    def _find(self, note_id):
        suffix = " [%s]" % note_id[:8]
        os.makedirs(self.notes, exist_ok=True)
        for name in sorted(os.listdir(self.notes)):
            if name.endswith(suffix) and os.path.isdir(os.path.join(self.notes, name)):
                return name
        return None

    def _folder(self, note_id, title):
        wanted = "%s [%s]" % (clean_name(title, 60) or "Untitled", note_id[:8])
        current = self._find(note_id)
        if current is None:
            os.makedirs(os.path.join(self.notes, wanted), exist_ok=True)
            return wanted
        if current != wanted:
            target = os.path.join(self.notes, wanted)
            if current.lower() == wanted.lower() or not os.path.exists(target):
                os.rename(os.path.join(self.notes, current), target)
                for link in self._links():
                    if self._link_target(link) == current:
                        self._point(link, wanted)
                return wanted
        return current

    # Which page images the Mac has, by fingerprint, so the iPad sends only changes.

    def _state_path(self, note_id):
        return os.path.join(self.states, note_id + ".json")

    def _load_state(self, note_id):
        try:
            with open(self._state_path(note_id), "rb") as handle:
                data = json.load(handle)
            pages = data.get("pages")
            if isinstance(pages, dict):
                return {"pages": {key: value for key, value in pages.items()
                                  if key.isdigit() and isinstance(value, dict)},
                        "sessionId": canonical_uuid(data.get("sessionId"))}
        except (OSError, ValueError, AttributeError):
            pass
        return {"pages": {}, "sessionId": None}

    def _save_state(self, note_id, state):
        os.makedirs(self.states, exist_ok=True)
        write_atomic(self._state_path(note_id), json.dumps(state).encode("utf-8"))

    def stored_pages(self, note_id, title):
        with self.lock:
            folder = os.path.join(self.notes, self._folder(note_id, title))
            pages = self._load_state(note_id)["pages"]
            return {key: info.get("fingerprint", "") for key, info in pages.items()
                    if os.path.exists(os.path.join(folder, page_file(int(key))))}

    def save_page(self, note_id, title, index, fingerprint, png):
        with self.lock:
            folder = os.path.join(self.notes, self._folder(note_id, title))
            state = self._load_state(note_id)
            # Forget the old fingerprint before replacing the image, so a crash in
            # between can never pair the old fingerprint with the new picture.
            if state["pages"].pop(str(index), None) is not None:
                self._save_state(note_id, state)
            write_atomic(os.path.join(folder, page_file(index)), png)
            state["pages"][str(index)] = {"fingerprint": fingerprint, "receivedAt": now_iso()}
            self._save_state(note_id, state)

    def commit(self, note_id, note):
        """Writes note.json and current-page.png, and points the note's session
        (and `live`) at it. Returns the session name used and the missing pages."""
        with self.lock:
            name = self._folder(note_id, note["title"])
            folder = os.path.join(self.notes, name)
            state = self._load_state(note_id)
            count = note["pageCount"]
            session_id = note["sessionId"]
            link_name = self._session_link(session_id, note["sessionTitle"])

            # Moved to another session: the old one stops showing this note.
            previous = state.get("sessionId")
            if previous and previous != session_id:
                old = self._find_session_link(previous)
                if old and self._link_target(os.path.join(self.sessions, old)) == name:
                    os.unlink(os.path.join(self.sessions, old))
            state["sessionId"] = session_id

            # Pages the note no longer has.
            for key in [key for key in state["pages"] if int(key) > count]:
                del state["pages"][key]
            for entry in os.listdir(folder):
                match = PAGE_FILE.match(entry)
                if match and int(match.group(1)) > count:
                    os.unlink(os.path.join(folder, entry))

            pages, missing = [], []
            for index in range(1, count + 1):
                info = state["pages"].get(str(index))
                if info and os.path.exists(os.path.join(folder, page_file(index))):
                    pages.append({"page": index, "file": page_file(index),
                                  "receivedAt": info.get("receivedAt")})
                else:
                    missing.append(index)

            current = note["currentPage"]
            source = os.path.join(folder, page_file(current))
            current_copy = os.path.join(folder, "current-page.png")
            if os.path.exists(source):
                with open(source, "rb") as handle:
                    write_atomic(current_copy, handle.read())
            elif os.path.exists(current_copy):
                os.unlink(current_copy)  # never show an older page as the current one

            document = {
                "title": note["title"],
                "session": {"id": session_id, "title": note["sessionTitle"],
                            "folder": "sessions/" + link_name},
                "currentPage": current,
                "currentPageFile": "current-page.png" if os.path.exists(current_copy) else None,
                "pageCount": count,
                "pages": pages,
                "pagesStillArriving": missing,
                "paperStyle": note["paperStyle"],
                "ipadState": note["state"],
                "lastEditOnIPad": note["editedAt"],
                "receivedAt": now_iso(),
                "fromDevice": note["device"],
                "noteId": note_id,
            }
            write_atomic(os.path.join(folder, "note.json"),
                         (json.dumps(document, indent=2, ensure_ascii=False) + "\n").encode("utf-8"))
            self._save_state(note_id, state)
            self._point(os.path.join(self.sessions, link_name), name)
            self._point(os.path.join(self.root, "live"), name)
            self._write_index()
            return missing

    # sessions/<name> and live are links to note folders.

    def _find_session_link(self, session_id):
        suffix = " [%s]" % session_id[:8]
        os.makedirs(self.sessions, exist_ok=True)
        for entry in sorted(os.listdir(self.sessions)):
            if entry.endswith(suffix):
                return entry
        return None

    def _session_link(self, session_id, title):
        """sessions/<session title> [<first 8 of its id>], renamed when the title changes."""
        wanted = "%s [%s]" % (clean_name(title, 50).lstrip(". ") or "Session", session_id[:8])
        current = self._find_session_link(session_id)
        if current is None or current == wanted:
            return wanted
        if current.lower() == wanted.lower() or not os.path.lexists(os.path.join(self.sessions, wanted)):
            os.rename(os.path.join(self.sessions, current), os.path.join(self.sessions, wanted))
            return wanted
        return current

    def _links(self):
        os.makedirs(self.sessions, exist_ok=True)
        return [os.path.join(self.root, "live")] + [
            os.path.join(self.sessions, entry) for entry in sorted(os.listdir(self.sessions))]

    @staticmethod
    def _link_target(link):
        try:
            return os.path.basename(os.readlink(link))
        except OSError:
            return None

    def _point(self, link, name):
        """Atomically points `link` at notes/<name>."""
        target = os.path.relpath(os.path.join(self.notes, name), os.path.dirname(link))
        try:
            if os.readlink(link) == target:
                return
        except OSError:
            if os.path.lexists(link):
                log("Leaving %s alone: it is not a link" % link)
                return
        temp = os.path.join(os.path.dirname(link), ".link-%d" % os.getpid())
        if os.path.lexists(temp):
            os.unlink(temp)
        os.symlink(target, temp)
        os.replace(temp, link)

    def _write_index(self):
        """sessions.json: the note shared with each Claude session, by session id."""
        sessions = {}
        for link in self._links()[1:]:
            if not os.path.islink(link):
                continue
            try:
                with open(os.path.join(link, "note.json"), "rb") as handle:
                    note = json.load(handle)
            except (OSError, ValueError):
                continue
            session = note.get("session")
            if not isinstance(session, dict) or not canonical_uuid(session.get("id")):
                continue
            sessions[session["id"]] = {
                "title": session.get("title"),
                "folder": "sessions/" + os.path.basename(link),
                "note": note.get("title"),
                "currentPage": note.get("currentPage"),
                "pageCount": note.get("pageCount"),
                "ipadState": note.get("ipadState"),
                "receivedAt": note.get("receivedAt"),
            }
        write_atomic(os.path.join(self.root, "sessions.json"),
                     (json.dumps({"sessions": sessions, "updatedAt": now_iso()}, indent=2,
                                 ensure_ascii=False) + "\n").encode("utf-8"))


# ---------------------------------------------------------------------------
# Allowed iPads


class Devices:
    """iPads allowed to send. Only a hash of each token is stored."""

    def __init__(self, path):
        self.path = path
        self.lock = threading.Lock()
        self.entries = self._load()

    def _load(self):
        try:
            with open(self.path, "rb") as handle:
                entries = json.load(handle).get("devices", [])
            return [entry for entry in entries
                    if isinstance(entry, dict) and isinstance(entry.get("tokenHash"), str)]
        except FileNotFoundError:
            return []
        except (OSError, ValueError, AttributeError):
            log("Couldn't read %s, so iPads will need to connect again" % self.path)
            return []

    def _save(self):
        write_atomic(self.path, (json.dumps({"devices": self.entries}, indent=2) + "\n").encode("utf-8"))

    @staticmethod
    def _hash(token):
        return hashlib.sha256(token.encode("ascii")).hexdigest()

    def add(self, device_id, name):
        token = secrets.token_hex(32)
        with self.lock:
            # One token per iPad: connecting again replaces the old one.
            self.entries = [entry for entry in self.entries if entry.get("deviceId") != device_id]
            self.entries.append({"deviceId": device_id, "name": name,
                                 "tokenHash": self._hash(token), "allowedAt": now_iso()})
            self._save()
        return token

    def find(self, token):
        if not isinstance(token, str) or not TOKEN.match(token):
            return None
        digest = self._hash(token)
        with self.lock:
            for entry in self.entries:
                if hmac.compare_digest(entry["tokenHash"], digest):
                    return entry
        return None

    def forget_all(self):
        with self.lock:
            count = len(self.entries)
            self.entries = []
            self._save()
        return count


DIALOG = """on run argv
    set deviceName to item 1 of argv
    set address to item 2 of argv
    set reply to display dialog "Allow “" & deviceName & "” to send live notes from Ruled to this Mac?" & return & return & "Claude Code on this Mac will be able to read the pages it sends. (Request from " & address & ")" with title "Ruled Live" buttons {"Don’t Allow", "Allow"} default button "Don’t Allow" with icon note giving up after %d
    if gave up of reply then return "timeout"
    return button returned of reply
end run""" % DIALOG_SECONDS


def ask_to_allow(device_name, address):
    """Shows the Allow dialog on this Mac. The name is passed as an argument, never as script."""
    try:
        result = subprocess.run(["/usr/bin/osascript", "-e", DIALOG, device_name, address],
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                universal_newlines=True, timeout=DIALOG_SECONDS + 20)
    except (OSError, subprocess.SubprocessError) as error:
        log("Couldn't show the Allow dialog: %s" % error)
        return False
    return result.returncode == 0 and result.stdout.strip() == "Allow"


# ---------------------------------------------------------------------------
# Protocol: each message is [u32 header length][u32 payload length][JSON header][payload]


class ProtocolError(Exception):
    pass


def recv_exact(sock, count):
    chunks, remaining = [], count
    while remaining:
        chunk = sock.recv(min(remaining, 1 << 20))
        if not chunk:
            raise EOFError()
        chunks.append(chunk)
        remaining -= len(chunk)
    return b"".join(chunks)


def read_frame(sock):
    """One request as (header, payload), or None when the iPad hung up."""
    first = sock.recv(8)
    if not first:
        return None
    prefix = first + recv_exact(sock, 8 - len(first)) if len(first) < 8 else first
    header_size, payload_size = struct.unpack(">II", prefix)
    if not 0 < header_size <= MAX_HEADER or payload_size > MAX_PAYLOAD:
        raise ProtocolError("message too large")
    raw = recv_exact(sock, header_size)
    payload = recv_exact(sock, payload_size) if payload_size else b""
    try:
        header = json.loads(raw.decode("utf-8"))
    except ValueError:
        raise ProtocolError("unreadable message")
    if not isinstance(header, dict) or not isinstance(header.get("type"), str):
        raise ProtocolError("unreadable message")
    return header, payload


def send_frame(sock, header, payload=b""):
    raw = json.dumps(header, separators=(",", ":")).encode("utf-8")
    sock.sendall(struct.pack(">II", len(raw), len(payload)) + raw + payload)


class Connection:
    """One connection from an iPad."""

    def __init__(self, address):
        self.address = address
        self.device = None
        self.note_id = None
        self.title = "Untitled"
        self.session_id = None
        self.session_title = "Claude session"
        self.pages_sent = 0


class Receiver:
    def __init__(self, library, devices, receiver_id, name, auto_approve):
        self.library = library
        self.devices = devices
        self.receiver_id = receiver_id
        self.name = name
        self.auto_approve = auto_approve
        self.dialog_lock = threading.Lock()
        self.cooldown = {}
        self.cooldown_lock = threading.Lock()
        self.last_state = {}

    def handle(self, conn, header, payload):
        """Returns (reply, keep the connection open)."""
        kind = header["type"]
        if kind == "pair":
            return self.pair(conn, header)
        if kind == "hello":
            return self.hello(conn, header)
        if kind == "sessions":
            return self.list_sessions(conn, header)
        if conn.device is None:
            return {"type": "unauthorized"}, False
        if kind == "page":
            return self.page(conn, header, payload)
        if kind == "commit":
            return self.commit(conn, header)
        return {"type": "error", "message": "Unknown request."}, False

    @staticmethod
    def _protocol_ok(header):
        version = header.get("protocol")
        return is_int(version) and 1 <= version <= PROTOCOL

    def pair(self, conn, header):
        if not self._protocol_ok(header):
            return {"type": "error", "message": "Update Ruled Live on the Mac."}, False
        device_id = canonical_uuid(header.get("deviceId"))
        if device_id is None:
            return {"type": "error", "message": "Bad request."}, False
        name = clean_name(header.get("deviceName"), 40) or "An iPad"
        with self.cooldown_lock:
            if self.cooldown.get(conn.address, 0) > time.monotonic():
                return {"type": "denied", "reason": "Wait a moment, then try again."}, False
        if not self.dialog_lock.acquire(blocking=False):
            return {"type": "denied", "reason": "The Mac is already asking about another device."}, False
        try:
            log("%s (%s) asks to connect" % (name, conn.address))
            allowed = self.auto_approve or ask_to_allow(name, conn.address)
        finally:
            self.dialog_lock.release()
        if not allowed:
            with self.cooldown_lock:
                self.cooldown[conn.address] = time.monotonic() + DENY_COOLDOWN
            log("Not allowed: %s (%s)" % (name, conn.address))
            return {"type": "denied", "reason": "It wasn’t allowed on the Mac."}, False
        token = self.devices.add(device_id, name)
        log("Allowed: %s (%s)" % (name, conn.address))
        return {"type": "paired", "token": token, "receiverId": self.receiver_id,
                "receiverName": self.name}, False

    def hello(self, conn, header):
        if not self._protocol_ok(header):
            return {"type": "error", "message": "Update Ruled Live on the Mac."}, False
        device = self.devices.find(header.get("token"))
        if device is None:
            return {"type": "unauthorized"}, False
        note_id = canonical_uuid(header.get("noteId"))
        if note_id is None:
            return {"type": "error", "message": "Bad request."}, False
        conn.device = device
        conn.note_id = note_id
        session_id = canonical_uuid(header.get("sessionId"))
        if session_id is None:
            return {"type": "error", "message": "Pick a Claude session for this note."}, False
        conn.title = clean_title(header.get("title"))
        conn.session_id = session_id
        conn.session_title = clean_title(header.get("sessionTitle"))
        pages = self.library.stored_pages(note_id, conn.title)
        return {"type": "ready", "pages": pages, "receiverName": self.name}, True

    def list_sessions(self, conn, header):
        """The Claude Code sessions on this Mac, for the iPad to pick from."""
        if not self._protocol_ok(header):
            return {"type": "error", "message": "Update Ruled Live on the Mac."}, False
        if self.devices.find(header.get("token")) is None:
            return {"type": "unauthorized"}, False
        return {"type": "sessions", "sessions": recent_claude_sessions()}, False

    def page(self, conn, header, payload):
        index = header.get("index")
        fingerprint = header.get("fingerprint")
        if not is_int(index) or not 1 <= index <= MAX_PAGES:
            return {"type": "error", "message": "Bad page number."}, False
        if not isinstance(fingerprint, str) or not HEX.match(fingerprint):
            return {"type": "error", "message": "Bad fingerprint."}, False
        if len(payload) < 33 or not payload.startswith(PNG_MAGIC) or payload[12:16] != b"IHDR":
            return {"type": "error", "message": "That page isn't a PNG."}, False
        width, height = struct.unpack(">II", payload[16:24])
        if not (0 < width <= 6000 and 0 < height <= 8000):
            return {"type": "error", "message": "That page image is too large."}, False
        self.library.save_page(conn.note_id, conn.title, index, fingerprint, payload)
        conn.pages_sent += 1
        return {"type": "ok"}, True

    def commit(self, conn, header):
        count = header.get("pageCount")
        current = header.get("currentPage")
        if not (is_int(count) and 1 <= count <= MAX_PAGES and is_int(current) and 1 <= current <= count):
            return {"type": "error", "message": "Bad page count."}, False
        conn.title = clean_title(header.get("title", conn.title))
        if "sessionId" in header:
            session_id = canonical_uuid(header.get("sessionId"))
            if session_id is None:
                return {"type": "error", "message": "Bad session."}, False
            conn.session_id = session_id
        if "sessionTitle" in header:
            conn.session_title = clean_title(header.get("sessionTitle"))
        style = header.get("paperStyle")
        state = header.get("state")
        edited = header.get("editedAt")
        note = {
            "title": conn.title,
            "pageCount": count,
            "currentPage": current,
            "paperStyle": style if style in PAPER_STYLES else "lined",
            "state": state if state in IPAD_STATES else "writing",
            "editedAt": edited if isinstance(edited, str) and TIMESTAMP.match(edited) else None,
            "device": conn.device.get("name", "iPad"),
            "sessionId": conn.session_id,
            "sessionTitle": conn.session_title,
        }
        missing = self.library.commit(conn.note_id, note)
        previous = self.last_state.get(conn.note_id)
        self.last_state[conn.note_id] = (note["state"], current, count, conn.session_id)
        if conn.pages_sent or previous != self.last_state[conn.note_id]:
            sent = conn.pages_sent
            log("%s ← “%s”: page %d of %d on screen, %s%s%s" % (
                conn.session_title, conn.title, current, count,
                "%d page%s received" % (sent, "" if sent == 1 else "s") if sent else "no new pages",
                ", %d still to come" % len(missing) if missing else "",
                {"away": ", Ruled is in the background", "closed": ", note closed",
                 "stopped": ", sharing stopped"}.get(note["state"], "")))
        conn.pages_sent = 0
        return {"type": "ok", "receivedAt": now_iso()}, True


# ---------------------------------------------------------------------------
# Network


class Handler(socketserver.BaseRequestHandler):
    def handle(self):
        if not self.server.slots.acquire(blocking=False):
            return  # too many connections at once
        try:
            self._serve()
        finally:
            self.server.slots.release()

    def _serve(self):
        sock = self.request
        sock.settimeout(IDLE_TIMEOUT)
        conn = Connection(display_address(self.client_address[0]))
        receiver = self.server.receiver
        while True:
            try:
                frame = read_frame(sock)
            except ProtocolError as error:
                log("Dropped a connection from %s: %s" % (conn.address, error))
                return
            except (OSError, EOFError):
                return
            if frame is None:
                return
            header, payload = frame
            try:
                reply, keep_open = receiver.handle(conn, header, payload)
            except Exception as error:  # one bad request must never stop the receiver
                log("Couldn't handle %r from %s: %r" % (header.get("type"), conn.address, error))
                reply, keep_open = {"type": "error", "message": "The Mac couldn't save that."}, False
            try:
                send_frame(sock, reply)
            except OSError:
                return
            if not keep_open:
                return


class Server(socketserver.ThreadingMixIn, socketserver.TCPServer):
    daemon_threads = True
    allow_reuse_address = True
    address_family = socket.AF_INET6

    def __init__(self, port, receiver):
        self.receiver = receiver
        self.slots = threading.BoundedSemaphore(MAX_CONNECTIONS)
        socketserver.TCPServer.__init__(self, ("::", port), Handler)

    def server_bind(self):
        # Accept IPv4 and IPv6 on the same socket.
        self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
        socketserver.TCPServer.server_bind(self)


class Advertiser:
    """Announces the receiver on the local network (Bonjour) so the iPad finds it."""

    def __init__(self, instance_name, port, txt):
        self.instance_name = instance_name
        self.port = port
        self.txt = txt
        self._library = None
        self._ref = None
        self._child = None

    def _txt_record(self):
        record = b""
        for key, value in self.txt.items():
            item = ("%s=%s" % (key, value)).encode("utf-8")[:255]
            record += bytes([len(item)]) + item
        return record

    def start(self):
        return self._register() or self._register_with_tool()

    def _register(self):
        """In-process registration: it ends by itself whenever this process ends."""
        try:
            library = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
            register = library.DNSServiceRegister
        except (OSError, AttributeError):
            return False
        register.restype = ctypes.c_int32
        register.argtypes = [ctypes.POINTER(ctypes.c_void_p), ctypes.c_uint32, ctypes.c_uint32,
                             ctypes.c_char_p, ctypes.c_char_p, ctypes.c_char_p, ctypes.c_char_p,
                             ctypes.c_uint16, ctypes.c_uint16, ctypes.c_char_p,
                             ctypes.c_void_p, ctypes.c_void_p]
        ref = ctypes.c_void_p()
        txt = self._txt_record()
        name = self.instance_name.encode("utf-8") if self.instance_name else None
        error = register(ctypes.byref(ref), 0, 0, name, SERVICE_TYPE.encode("ascii"), None, None,
                         socket.htons(self.port), len(txt), txt, None, None)
        if error != 0:
            log("Bonjour registration failed (%d), trying dns-sd instead" % error)
            return False
        self._library, self._ref = library, ref
        return True

    def _register_with_tool(self):
        name = self.instance_name or computer_name()
        items = ["%s=%s" % item for item in self.txt.items()]
        # The shell stops dns-sd as soon as this process exits, however it exits.
        script = '"$@" >/dev/null 2>&1 & child=$!; read _ignored; kill "$child" 2>/dev/null'
        try:
            self._child = subprocess.Popen(
                ["/bin/sh", "-c", script, "sh", "/usr/bin/dns-sd", "-R", name, SERVICE_TYPE, "local",
                 str(self.port)] + items,
                stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            return True
        except OSError as error:
            log("Couldn't announce this Mac on the network (%s), so the iPad won't find it" % error)
            return False

    def stop(self):
        if self._ref is not None:
            deallocate = self._library.DNSServiceRefDeallocate
            deallocate.argtypes = [ctypes.c_void_p]
            deallocate(self._ref)
            self._ref = None
        if self._child is not None:
            try:
                self._child.stdin.close()
                self._child.wait(timeout=3)
            except (OSError, subprocess.SubprocessError):
                self._child.kill()
            self._child = None


def single_instance(private_dir):
    handle = open(os.path.join(private_dir, "receiver.lock"), "a")
    try:
        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        handle.close()
        return None
    return handle  # held for the life of the process


def load_receiver_id(private_dir):
    path = os.path.join(private_dir, "receiver.json")
    try:
        with open(path, "rb") as handle:
            value = canonical_uuid(json.load(handle).get("id"))
        if value:
            return value
    except (OSError, ValueError, AttributeError):
        pass
    value = str(uuid.uuid4())
    write_atomic(path, json.dumps({"id": value}).encode("utf-8"))
    return value


def main():
    parser = argparse.ArgumentParser(description="Receive live notes from Ruled on your iPad.")
    parser.add_argument("--dir", default=DEFAULT_DIR, help="where pages go (default: ~/RuledLive)")
    parser.add_argument("--port", type=int, default=0, help="TCP port (default: any free port)")
    parser.add_argument("--name", help="the name the iPad shows for this Mac (default: the Mac's name)")
    parser.add_argument("--forget-devices", action="store_true",
                        help="remove every allowed iPad, then exit")
    parser.add_argument("--auto-approve-for-testing", action="store_true", help=argparse.SUPPRESS)
    args = parser.parse_args()

    root = os.path.realpath(os.path.expanduser(args.dir))
    if args.auto_approve_for_testing and root == os.path.realpath(os.path.expanduser(DEFAULT_DIR)):
        parser.error("--auto-approve-for-testing only works with a separate --dir")

    library = Library(root)
    devices = Devices(os.path.join(library.private, "devices.json"))
    if args.forget_devices:
        count = devices.forget_all()
        print("Forgot %d iPad%s. %s" % (count, "" if count == 1 else "s",
                                        "They will need to connect again." if count else ""))
        return 0

    instance = single_instance(library.private)
    if instance is None:
        log("Ruled Live is already running for %s" % root)
        return 0

    name = clean_name(args.name or computer_name(), 60) or "Mac"
    receiver = Receiver(library, devices, load_receiver_id(library.private), name,
                        args.auto_approve_for_testing)
    server = Server(args.port, receiver)
    port = server.server_address[1]
    advertiser = Advertiser(args.name, port, {"v": PROTOCOL, "id": receiver.receiver_id, "name": name})
    advertiser.start()

    def stop(signum, frame):
        raise KeyboardInterrupt()

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGHUP, stop)

    log("Ruled Live is ready on “%s” (port %d). Pages will appear in %s" % (name, port, root))
    if args.auto_approve_for_testing:
        log("TEST MODE: every iPad is allowed without asking")
    try:
        server.serve_forever(poll_interval=0.5)
    except KeyboardInterrupt:
        pass
    finally:
        advertiser.stop()
        server.server_close()
        log("Ruled Live stopped")
    return 0


if __name__ == "__main__":
    sys.exit(main())
