"""Archives the addon's full AH scans into SQLite, then removes them from the saved file.

Run it through githooks/export-scans, which finds the game's files, refuses to run while
the game is open, and finds Python. Directly:

    python exporter/export_scans.py --db scans.sqlite [--keep] <path to TidesAuctionatorPlus.lua> ...

For each file it:
  1. reads TidesAuctionatorPlusScans (see Scanner.lua for the format),
  2. adds every scan the database doesn't have yet, one transaction per scan, and checks
     that the rows and listings written match the scan's own counts,
  3. only when every scan in the file is in the database, removes TidesAuctionatorPlusScans
     from the file, after saving a copy as TidesAuctionatorPlus.lua.before-export.bak.
     The rest of the file (TidesAuctionatorPlusDB) is left byte for byte as it was.

A scan is identified by realm, faction, character and start time, so running it again,
or after a crash at any point, adds nothing twice and loses nothing. With --keep the
scans are archived but left in the file.
"""

import argparse
import datetime
import hashlib
import os
import re
import sqlite3
import sys
import time

VARIABLE = b"TidesAuctionatorPlusScans = "
# The game writes each saved variable as one "Name = {" line at the start of a line, and
# the variable runs until the next such line. githooks/wow-folder.sh uses the same rule.
TOP_LEVEL = re.compile(rb"^[A-Za-z_][A-Za-z0-9_]* = ", re.MULTILINE)

# Listing fields in saved order, with the value an empty field stands for (Scanner.lua).
FIELDS = ("count", "buyout", "time_left", "n", "min_bid", "bid_amount", "sale_status", "mine")
DEFAULTS = (1, 0, None, 1, 0, 0, 0, 0)

SCHEMA = """
CREATE TABLE IF NOT EXISTS scans (
  id INTEGER PRIMARY KEY,
  realm TEXT NOT NULL,
  faction TEXT NOT NULL,
  character TEXT NOT NULL,
  start INTEGER NOT NULL,          -- unix time the scan was requested
  finish INTEGER,                  -- unix time it was saved
  complete INTEGER NOT NULL,       -- 0 if the AH closed before every listing was read
  total INTEGER,                   -- listings the server reported
  listings INTEGER NOT NULL,       -- listings read, = sum(n) of its rows
  rows INTEGER NOT NULL,           -- rows in listings
  items INTEGER,
  skipped INTEGER,
  uncached INTEGER,
  bytes INTEGER,
  server_seconds REAL,
  read_seconds REAL,
  format INTEGER NOT NULL,
  account TEXT,                    -- WTF account folder it was exported from
  exported_at INTEGER NOT NULL,
  UNIQUE (realm, faction, character, start)
);

-- One row per item. item_string is the link's item:... part with the viewer's level and
-- spec fields (9 and 10) left empty, so every character's scans share the same rows.
CREATE TABLE IF NOT EXISTS items (
  id INTEGER PRIMARY KEY,
  item_string TEXT NOT NULL UNIQUE,
  item_id INTEGER NOT NULL,
  name TEXT,
  quality INTEGER,
  level INTEGER,
  class_id INTEGER,
  subclass_id INTEGER
);

-- One row per distinct listing in a scan. n identical listings share a row. Prices are
-- in copper for the whole stack. time_left is 1 to 4 (short to very long), NULL if unknown.
CREATE TABLE IF NOT EXISTS listings (
  scan_id INTEGER NOT NULL REFERENCES scans(id),
  item INTEGER NOT NULL REFERENCES items(id),
  count INTEGER NOT NULL,
  buyout INTEGER NOT NULL,
  time_left INTEGER,
  n INTEGER NOT NULL,
  min_bid INTEGER NOT NULL,
  bid_amount INTEGER NOT NULL,
  sale_status INTEGER NOT NULL,
  mine INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS listings_item_scan ON listings (item, scan_id);

CREATE VIEW IF NOT EXISTS listings_view AS
SELECT s.start, datetime(s.start, 'unixepoch', 'localtime') AS scanned, s.realm, s.faction,
       i.item_id, i.name, i.item_string, l.count, l.buyout, l.time_left, l.n,
       l.min_bid, l.bid_amount, l.sale_status, l.mine, l.scan_id
FROM listings l JOIN scans s ON s.id = l.scan_id JOIN items i ON i.id = l.item;
"""


class ExportError(Exception):
    pass


# ---------------------------------------------------------------------------
# Reading the saved file

TOKEN = re.compile(
    r"""
    \s+ | --[^\n]* |                        # space, comments
    (?P<str>"[^"\\]*(?:\\.[^"\\]*)*") |
    (?P<num>-?(?:0[xX][0-9a-fA-F]+|(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?|inf|nan)) |
    (?P<word>[A-Za-z_][A-Za-z0-9_]*) |
    (?P<sym>[{}\[\]=,;])
    """,
    re.VERBOSE | re.DOTALL,
)

ESCAPES = {"n": "\n", "t": "\t", "r": "\r", "a": "\a", "b": "\b", "f": "\f", "v": "\v",
           "\\": "\\", '"': '"', "'": "'", "\n": "\n"}
ESCAPE = re.compile(r"\\(\d{1,3}|.)", re.DOTALL)


def unescape(body):
    def replace(match):
        code = match.group(1)
        if code.isdigit():
            return chr(int(code))
        if code in ESCAPES:
            return ESCAPES[code]
        raise ExportError("unknown escape \\%s in a string" % code)
    # The file is read as latin-1, so each character is one byte; decode the bytes as UTF-8.
    text = ESCAPE.sub(replace, body) if "\\" in body else body
    return text.encode("latin-1").decode("utf-8", "replace")


def tokens(text):
    pos, end = 0, len(text)
    while pos < end:
        match = TOKEN.match(text, pos)
        if not match:
            raise ExportError("can't read the saved file near: %r" % text[pos:pos + 40])
        pos = match.end()
        kind = match.lastgroup
        if kind:
            yield kind, match.group(kind)


class Parser:
    def __init__(self, text):
        self.tokens = tokens(text)
        self.advance()

    def advance(self):
        self.current = next(self.tokens, (None, None))

    def expect(self, value):
        if self.current[1] != value:
            raise ExportError("expected %r in the saved file, found %r" % (value, self.current[1]))
        self.advance()

    def value(self):
        kind, text = self.current
        self.advance()
        if kind == "str":
            return unescape(text[1:-1])
        if kind == "num":
            try:
                return int(text, 0)
            except ValueError:
                return float(text)
        if kind == "word" and text in ("true", "false", "nil"):
            return {"true": True, "false": False, "nil": None}[text]
        if text == "{":
            return self.table()
        raise ExportError("unexpected %r in the saved file" % text)

    def table(self):
        array, mapping = [], {}
        while self.current[1] != "}":
            if self.current[1] == "[":
                self.advance()
                key = self.value()
                self.expect("]")
                self.expect("=")
                mapping[key] = self.value()
            elif self.current[0] == "word" and self.current[1] not in ("true", "false", "nil"):
                key = self.current[1]
                self.advance()
                self.expect("=")
                mapping[key] = self.value()
            else:
                array.append(self.value())
            if self.current[1] in (",", ";"):
                self.advance()
            elif self.current[1] != "}":
                raise ExportError("expected , or } in the saved file, found %r" % self.current[1])
        self.advance()
        # Keys 1..n written as [1] = ... count as the array part.
        for index in range(len(array) + 1, len(array) + 1 + len(mapping)):
            if index not in mapping:
                break
            array.append(mapping.pop(index))
        if mapping and array:
            mapping["__array"] = array
            return mapping
        return array if array else mapping


def find_block(content):
    """Returns (start, end) of the scans variable in the file's bytes, or None."""
    for match in TOP_LEVEL.finditer(content):
        if content.startswith(VARIABLE, match.start()):
            following = TOP_LEVEL.search(content, match.end())
            return match.start(), following.start() if following else len(content)
    return None


def read_scans(content, span):
    text = content[span[0] + len(VARIABLE):span[1]].decode("latin-1")
    parser = Parser(text)
    variable = parser.value()
    if parser.current[0] is not None:
        raise ExportError("unexpected %r after the scans in the saved file" % parser.current[1])
    if not isinstance(variable, dict):
        variable = {} if variable == [] else variable
    if not isinstance(variable, dict):
        raise ExportError("TidesAuctionatorPlusScans isn't a table")
    return variable


# ---------------------------------------------------------------------------
# Archiving

def normalise(item_string):
    parts = item_string.split(":")
    for index in (9, 10):  # the viewer's level and spec
        if len(parts) > index:
            parts[index] = ""
    return ":".join(parts)


def as_int(value):
    return int(value) if value not in (None, "") else None


class Archive:
    def __init__(self, path):
        self.db = sqlite3.connect(path, isolation_level=None)
        self.db.execute("PRAGMA journal_mode = WAL")
        self.db.execute("PRAGMA synchronous = FULL")
        self.db.executescript(SCHEMA)
        self.items = dict(self.db.execute("SELECT item_string, id FROM items"))

    def find(self, scan):
        row = self.db.execute(
            "SELECT id, rows, listings FROM scans WHERE realm = ? AND faction = ? AND character = ? AND start = ?",
            scan_key(scan)).fetchone()
        return row

    def item_id(self, entry):
        fields = entry.split("\t")
        item_string = normalise(fields[0])
        known = self.items.get(item_string)
        if known:
            return known
        fields += [""] * (6 - len(fields))
        match = re.match(r"item:(-?\d+)", item_string)
        if not match:
            raise ExportError("unexpected item string %r" % fields[0])
        cursor = self.db.execute(
            "INSERT INTO items (item_string, item_id, name, quality, level, class_id, subclass_id)"
            " VALUES (?, ?, ?, ?, ?, ?, ?)",
            (item_string, int(match.group(1)), fields[1] or None, as_int(fields[2]),
             as_int(fields[3]), as_int(fields[4]), as_int(fields[5])))
        self.items[item_string] = cursor.lastrowid
        return cursor.lastrowid

    def add(self, scan, item_list, account):
        """Adds one scan in its own transaction. Returns the number of rows written."""
        self.db.execute("BEGIN IMMEDIATE")
        try:
            cached_items = dict(self.items)
            cursor = self.db.execute(
                "INSERT INTO scans (realm, faction, character, start, finish, complete, total,"
                " listings, rows, items, skipped, uncached, bytes, server_seconds, read_seconds,"
                " format, account, exported_at)"
                " VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                scan_key(scan) + (
                    as_int(scan.get("finish")), 1 if scan.get("complete") else 0,
                    as_int(scan.get("total")), int(scan["listings"]), int(scan["rows"]),
                    as_int(scan.get("items")), as_int(scan.get("skipped")),
                    as_int(scan.get("uncached")), as_int(scan.get("bytes")),
                    scan.get("serverSeconds"), scan.get("readSeconds"), int(scan["format"]),
                    account, int(time.time())))
            scan_id = cursor.lastrowid

            local_ids = {}
            rows, listings = [], 0
            for line in "".join(scan.get("data") or []).split("\n"):
                if not line:
                    continue
                index, _, rest = line.partition(":")
                index = int(index)
                item = local_ids.get(index)
                if item is None:
                    if not 1 <= index <= len(item_list):
                        raise ExportError("a scan refers to item %d, but the item list has %d"
                                          % (index, len(item_list)))
                    item = local_ids[index] = self.item_id(item_list[index - 1])
                for listing in rest.split(";"):
                    values = listing.split(",")
                    if len(values) > len(FIELDS):
                        raise ExportError("a listing has too many fields: %r" % listing)
                    row = [int(v) if v != "" else DEFAULTS[i] for i, v in enumerate(values)]
                    row += DEFAULTS[len(row):]
                    listings += row[3]
                    rows.append((scan_id, item, *row))
            self.db.executemany(
                "INSERT INTO listings (scan_id, item, count, buyout, time_left, n, min_bid,"
                " bid_amount, sale_status, mine) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)", rows)

            if len(rows) != int(scan["rows"]) or listings != int(scan["listings"]):
                raise ExportError(
                    "scan %s: read %d rows and %d listings, but the scan says %s and %s"
                    % (describe(scan), len(rows), listings, scan["rows"], scan["listings"]))
            self.db.execute("COMMIT")
            return len(rows)
        except BaseException:
            self.db.execute("ROLLBACK")
            self.items = cached_items
            raise


def scan_key(scan):
    return (scan.get("realm") or "", scan.get("faction") or "", scan.get("character") or "",
            int(scan["start"]))


def describe(scan):
    when = datetime.datetime.fromtimestamp(int(scan["start"])).strftime("%Y-%m-%d %H:%M")
    return "%s by %s" % (when, scan.get("character") or "?")


def export_file(path, archive, keep):
    with open(path, "rb") as file:
        content = file.read()
    before = os.stat(path)
    account = os.path.basename(os.path.dirname(os.path.dirname(os.path.abspath(path))))

    span = find_block(content)
    if span is None:
        print("export-scans: %s has no scans." % account)
        return
    variable = read_scans(content, span)
    scans = variable.get("scans") or []
    item_list = variable.get("itemList") or []
    if variable.get("items") or any(s.get("format") != 2 for s in scans):
        raise ExportError("%s has scans in the old format. Log in to the game once so the addon"
                          " converts them, then log out and run this again." % account)

    added = skipped = 0
    for scan in scans:
        if archive.find(scan):
            skipped += 1
            continue
        rows = archive.add(scan, item_list, account)
        added += 1
        print("export-scans: archived the scan from %s, %d listings in %d rows%s."
              % (describe(scan), int(scan["listings"]), rows,
                 "" if scan.get("complete") else " (incomplete)"))
    if skipped:
        print("export-scans: %d scan(s) in %s were already archived." % (skipped, account))

    # Every scan must be in the database, with the counts the file has, before any is removed.
    for scan in scans:
        found = archive.find(scan)
        if not found or found[1] != int(scan["rows"]) or found[2] != int(scan["listings"]):
            raise ExportError("the scan from %s isn't fully in the database, so nothing was"
                              " removed from the saved file." % describe(scan))

    if keep:
        print("export-scans: left the scans in %s's saved file (--keep)." % account)
        return

    # Remove the scans only if the file hasn't changed since it was read.
    after = os.stat(path)
    if (after.st_size, after.st_mtime_ns) != (before.st_size, before.st_mtime_ns):
        raise ExportError("%s changed while it was being exported, so its scans were left in"
                          " it. Run this again." % path)
    with open(path, "rb") as file:
        if hashlib.sha256(file.read()).digest() != hashlib.sha256(content).digest():
            raise ExportError("%s changed while it was being exported. Run this again." % path)

    backup = path + ".before-export.bak"
    temporary = path + ".export.tmp"
    with open(backup, "wb") as file:
        file.write(content)
        file.flush()
        os.fsync(file.fileno())
    with open(temporary, "wb") as file:
        file.write(content[:span[0]] + content[span[1]:])
        file.flush()
        os.fsync(file.fileno())
    os.replace(temporary, path)
    print("export-scans: removed %d scan(s) from %s's saved file (%.1f MB to %.1f MB)."
          % (len(scans), account, len(content) / 1e6, (len(content) - span[1] + span[0]) / 1e6))


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--db", required=True, help="the SQLite database to add the scans to")
    parser.add_argument("--keep", action="store_true",
                        help="archive the scans but leave them in the saved file")
    parser.add_argument("files", nargs="+", help="TidesAuctionatorPlus.lua files")
    options = parser.parse_args()

    archive = Archive(options.db)
    try:
        for path in options.files:
            export_file(path, archive, options.keep)
    except ExportError as error:
        print("export-scans: %s" % error, file=sys.stderr)
        return 1
    finally:
        archive.db.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
