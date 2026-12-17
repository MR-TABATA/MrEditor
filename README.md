# MrEditor

**English** | [日本語](README.ja.md)

**The Mac editor for text you didn't write.**

Logs. CSVs. Exports, dumps, diffs. Text that arrived from somewhere else — so you don't get to
choose its size, its encoding, or how badly it is formatted. MrEditor opens it, filters it, lines
up its columns, compares it, fixes it, and saves it without ever leaving the file half-written.

That is also why there is no autocomplete and no LSP here: this is not for writing code, it is for
**finding out what happened and correcting it**.

Japan's full corporate registry as CSV — **1.18 GiB, 5,816,535 rows** — starts displaying in
**52–60 ms** (five runs). Excel opens the same file and stops at **1,048,576 rows**, its hard
limit, taking about 60 seconds and 2.24 GB to drop 4,767,959 rows. **Nothing on the screen it
 leaves you with says they are gone** — whether a dialog appeared while it was loading, I did not
 check. Numbers never opened
it at all.

Size is not the trick, it is the floor: a **10 GB, 86,420,337-line** log starts displaying in
about **100 ms** (ten runs: 97–107 ms), `vmmap` reports **0 bytes dirty** for it, and jumping to
the last line takes **0.1 ms**. Nothing about the app changes as the file grows.

(All measured 2026-09-03 on the shipping 1.14.0 build, Apple Silicon. Ranges are what several
runs actually produced, not the best one — see [Performance](#performance) for how to reproduce
them.)

> It started life as a fast **read-only** viewer (full-file search, filtered view / live grep,
> `tail -f`). **v0.4 makes the name literal**: it edits and saves too.

And it can **`tail -f` a growing 10 GB log (⌥⌘F) while you edit it in place** — without reloading.
The mmap index extends by the new bytes only, so it holds up even while the file is still being
written at 10 GB. Editors that tail (BBEdit, Sakura) reload the whole file; log viewers that scale
to 10 GB (klogg, lnav) are read-only. **Following a multi-GB log incrementally while staying
editable — we couldn't find that combination anywhere else.**

![Four kinds of text you didn't write, open in MrEditor: a service log, a 5.8-million-row CSV filtered to matching rows with its columns still lined up, a minified JSON response pretty-printed, and two config files diffed down to the character that changed](docs/img/four-kinds-of-text.jpg)

*Left to right, top to bottom: a service log; a 5,816,535-row CSV filtered while its columns stay lined up; a minified JSON response pretty-printed; two config files compared down to the character that changed. None of it was written by the person looking at it.*

![Opening a 10 GB, 86,420,337-line log in MrEditor — it paints immediately, and the line index keeps building in the background](docs/img/10gb-dark.png)

<p align="center">
  <img src="docs/img/structured-dark.png" width="49%" alt="CSV aligned into monospaced columns (structured view)">
  <img src="docs/img/search-10gb-dark.png" width="49%" alt="Full-file search across a 10 GB log">
</p>

## Why

The usual answer on macOS is `NSTextView`, but it keeps the whole document in
`NSTextStorage`. Hand it 10 GB and it falls over. MrEditor takes the large-log-viewer
approach (klogg / glogg / lnav):

- **mmap** the file — never load the whole thing into memory.
- Keep a **sparse line index** (line number + byte offset every 2,000 lines → 670 KB for this file, ~800 KB for 100 M lines).
- **Draw only the visible lines** with Core Text, on a fixed-size view driven by a custom
  line-unit `NSScroller` (so we never build a 1.6-billion-point document view that would
  blow past float precision).

See [docs/ARCHITECTURE_v0.1.md](docs/ARCHITECTURE_v0.1.md) for the full design.

## Features

<!-- 版数はここに書かない。9 リリースぶん「(1.2)」のまま放置して嘘になった。
     どの版で入ったかは各項目と下のロードマップが持つ。 -->

**Toolbar** — the defaults are this app saying what it is
- **Structured View, Filter, Compare, Follow (`tail -f`)**, plus a sidebar toggle.
  Everything here used to live in menus and shortcuts, which means it did not exist for anyone
  who just launched the app.
- Search, save, go-to-line and font size are deliberately **not** in the defaults — ⌘F and ⌘S are
  already known to everyone, and adding them makes the window look like every other editor.
  They are all in *Customize Toolbar…*, along with everything else (like clipboard history).
- In a narrow window items fold into » from the right, so **Follow mode disappears first and
  Structured View survives longest** — the order is the priority.

**Viewing**
- Opens arbitrarily large text files (validated at 10 GB) with near-instant first paint.
- Automatic encoding detection: **UTF-8 / Shift-JIS / EUC-JP** (verified on real files).
- Custom line-unit scroller and keyboard navigation (arrows, page, home/end).
- **Go to line (⌘L)** and **adjustable font size (⌘+ / ⌘- / ⌘0)** — persisted across launches.
- **Follow mode (`tail -f`, ⌥⌘F)** — auto-scrolls as the file grows. It **extends the index
  incrementally instead of reloading**, so it holds up on a 10 GB log that's still being written
  (following pauses while you have unsaved edits, and resumes on save).
- Copy the visible range (⌘C). Status bar: encoding, line count, file size, indexing progress.

**Editing (new in v0.4)**
- **Edit and save files of any size** — small files load into an `NSTextView`; large files edit
  through a **piece table** over the mmap, so even a huge log stays responsive while you type.
- **Atomic save** — writes to a temporary file and swaps it in, so the original is never left half-written.
- **Choose the save encoding** — convert between **UTF-8 / Shift-JIS / EUC-JP**; line endings are
  normalized to the file's own EOL (LF / CRLF).
- New (⌘N), Save (⌘S), Save As (⌘⇧S), and Revert to saved.

**Workspace**
- Open **multiple files at once** and switch between them from a **sidebar** list.
- **Close from the sidebar** — each row has a close (×) button; **unsaved documents are color-coded**.
- **Session restore (new in v0.7)** — your sidebar comes back on launch (order and active tab
  included; files that vanished are skipped). **Unsaved new documents are restored with their text**,
  so quitting never nags you to save a scratch tab (unsaved edits to *saved* files are still confirmed).
- **Unsaved tabs are named after their first line (new in 1.25.0)** — a pasted snippet or a new document is no longer
  a row of identical "Untitled" tabs. The tab takes the first non-empty line of its text (a line longer than 24 characters
  is cut with an ellipsis), and the sidebar and the title bar follow as you edit that line. An empty document stays "Untitled".
- **Resizable sidebar (new in 1.26.0)** — drag the right edge of the sidebar to freely adjust its width (140 to 500 pt,
  clamped to 40% of the window width). Double-click the right edge to reset to the default 200 pt. Your preferred width is automatically remembered and restored.
- **Recent files** (File ▸ Open Recent).
- Drag a file onto the window to open it.
- **Finder integration (new in v0.8)** — MrEditor appears in Finder's *Open With* for `.log`,
  `.txt`, `.csv`, `.json` and friends. It never steals the default app.
- **Print & PDF export (new in v0.8)** — File ▸ Print… (⌘P). The print dialog's
  *PDF ▸ Save as PDF* gives you a PDF. Disabled for huge files (millions of pages).
- **Update check (new in v0.8)** — tells you when a newer version ships (on launch, once a day).
  It never replaces anything; it just opens the download page. Turn it off in Preferences ▸ General.

**Customization (new in v0.5)**
- **Fonts** — pick any monospaced family and size (Preferences ▸ Display), persisted across launches.
- **Display** — tab width (2/4/8), line spacing, current-line highlight, caret shape (bar / block / underline), and soft-wrap.
- **Color themes** — System (auto light/dark), Solarized Dark / Light, Monokai, Dracula, Nord, Grass, Red Sands, or fully custom colors — applied to
  the text **and** the surrounding UI (sidebar, gutter, status bar, title bar).
- **Background opacity** — make the whole window translucent so the desktop shows through (iTerm-style; Preferences ▸ Colors).
- **ANSI colors** — colorize ANSI escapes (`ESC[…m`) in logs while viewing (the escape sequences are stripped automatically).

**Search** (⌘F) — streams over the mmap, never loads the file
- Instant highlight of matches in the visible lines, plus a background full-file scan
  with an exact match count (capped at 1,000,000 matching lines).
- **Multi-term AND** (space-separated), **regular expressions** (`.*` toggle — including **lookahead / lookbehind** assertions), and a **case-sensitive** toggle.
- Find next / previous, jumping to each matching line.
- **Filtered view / live grep** — show only matching lines, keeping their real line numbers.
  **At any size, since 1.11**: it used to be large-file-only, so it was greyed out on the ordinary
  few-KB files you actually edit. Filtering is read-only, and saving while filtered still writes
  the whole file, not the rows you can see.
- **Pipes and gzip, taken as they come (since 1.13.0)** — `kubectl logs -f pod/api | mreditor`
  pipes straight in (`sh scripts/install-cli.sh` installs the `mreditor` command), and
  `app.log.gz` and `logs.zip` are expanded before they open, whether you double-click them or
  pass them on the command line — a zip with several files asks which one you want. **The decision is made from the bytes**, not the extension: a `.log` that is
  really gzip opens expanded, and a `.gz` that is really plain text opens as it is.
  **A pipe opens at its first byte and follows the tail while the stream is still arriving**
  (`tail -f app.log | mreditor`, since 1.22.0): press `⌘F` and narrow to the matching lines while it
  flows, and following stops when the input ends. Run `| mreditor` again and the new stream joins the
  open window as another tab. Stream tabs are not restored at the next launch — the pipe is gone, so
  they would only show a frozen fragment. **Help ▸ Use from Terminal…** has the install command and
  examples.
- **Use it as `$EDITOR` (since 1.32.0)** — `git config --global core.editor "mreditor --wait"` (after installing the `mreditor` command once from
  **Help ▸ Use from Terminal…**), and `git commit` opens the message in MrEditor and **waits until you close the tab**.
  Quitting MrEditor (`⌘Q`) also lets the caller continue; `⌘S` alone does not, because you may save many times.
  Closing without saving still returns 0 — git aborts on an empty message. A banner at the bottom left of the
  tab says the caller is waiting. Bad paths (missing, a folder, gzip/zip) and a crashed MrEditor return 1; `Ctrl-C` in
  the terminal returns 130 and the tab simply stays open. Works for `crontab -e`, `kubectl edit` and anything else
  that calls `$EDITOR`.
- **Bookmarks (since 1.13.0)** — `⌘B` marks the current line; `⌘'` / `⇧⌘'` jump to the next and previous mark — you move between
  marks far more often than you set them, so moving is the two-key one. Investigation goes back and forth, and you can hold one or two return points in your
  head before you start writing line numbers on paper. Marks show in the gutter, live for the session,
  and nothing is written to the file. **Click a line number to set or clear its mark** (since 1.21.0).
  The **bookmark button** beside the funnel in the search bar shows *only* the marked lines — the
  marks you made while narrowing, gathered in one place — and pressing it again brings the whole file
  back. In that view one click on the gutter clears a mark but keeps the line (so you can put it
  back); a double click removes the mark and the line.
- **`⌘F` opens the way you left it (since 1.12.6)** — the funnel (matching lines only) remembers the
  state you last put it in. While you read something structured, the point is to *narrow*, not to jump
  between matches, so you no longer spend a keystroke re-enabling it each time. Panes that cannot
  filter (structured, JSON) are left alone and pick it up again when you come back. Off by default —
  if you never use the funnel, `⌘F` opens exactly as before.
- **The lines around each match (since 1.12.5)** — `grep -C`. Type a number into the **`±` box** in
  the search bar, or press **⌥⌘] / ⌥⌘[** to open and close it one line at a time. Filtering leaves
  you the matching line and nothing else, but what went wrong is usually in the line before it.
  Overlapping windows never repeat a line, and the gutter keeps the real line numbers, so you can
  see where the text jumps. The value is remembered (up to 100 lines).
- **Works with Structured View on (since 1.11)** — filter a CSV down to the matching rows and the
  columns stay lined up. Replace is the one thing refused while formatting is on: rewriting through
  a padded view would change something other than what you are looking at.
- **In the editing pane too (fixed in 1.10.1)** — files under 8 MB open in the editing pane, where ⌘F
  searches and replaces as well: every match highlighted, ⌘G / ⇧⌘G to step through (wrapping at the end),
  Replace and Replace All (one undo), and case-preserving replace.

**Remote (new in v1.14.0)** — File ▸ Open Remote… (`⌃⌘O`)
- `ssh host:/var/log/app.log` opens a log that lives on another machine.
  **Nothing is downloaded** — only the part you look at is fetched, so a 10GB file
  opens without a wait (if it downloaded first, `scp` would do the same job).
- **It opens at the tail.** Incidents are at the end. Line numbers are real
  (`wc -l` runs on the far side; only a number comes back).
- **Filtering runs over there** (`grep -n`): **matching lines and their numbers come
  back without transferring a single byte of the file.** The "Context" field adds lines
  around each match (like `grep -C`) — what a hit means is usually on the line before it.
  Tick "Regex" for `grep -E` (POSIX extended; no lookahead or lookbehind).
- **Follow the tail** ("Follow") streams `tail -f` from the far side. Stopping stops it
  over there too — **it does not leave processes running on your server.**
- **Edit in place (new in v1.20.0).** Double-click a line, edit, **⌘S**. Only the edited lines
  travel. The far side does the work: same byte length → overwritten in place (`dd`);
  different length → the file is rebuilt through a copy in the same folder, after you confirm.
  **If the line no longer matches what you opened, nothing is written.** Symbolic links,
  unwritable files and lines that are not valid UTF-8 are refused.
- **Point at a folder and you get a tree (new in v1.20.0).** `ssh host:/var/log` opens an
  expandable tree; the box above it filters by file name (names only — contents are not
  searched). Double-click or Return opens a file. The same tree opens for local folders
  (**File ▸ Open Folder…**, ⌥⇧⌘O).
- The last 10 connections are remembered (File ▸ Clear Remote Connection History).
- **⌘C copies the text only**, so it pastes into a local document, or into
  **Compare with Clipboard (⇧⌘D)** — filter remotely, compare locally.
- Authentication is left to `/usr/bin/ssh`: `ssh_config`, ProxyJump, jump hosts and
  ssh-agent all apply (**if your terminal can reach it, so can this**). No private key is stored.
- **It is a separate surface from the local viewer.** Structured view, diff and bookmarks
  do not apply to remote files yet. It depends on commands on the far side
  (`head` / `wc` / `tail` / `grep`); if any are missing — BusyBox, say — **only that
  feature is folded away, and it tells you why.**

**Compare / diff (new in v1.1)** — View ▸ Compare (Diff)
- Four ways in: **two files** (⇧⌘D), **two open documents** (unsaved text included — it compares what you see), **against the clipboard**, or **against a URL** (https — paste a link and it diffs what the web returns against what you have open).
- Side by side, with additions, deletions and changes colored. **Changed lines get a character-level diff**, so a single `status=200` → `500` stands out.
- **⇧⌘] / ⇧⌘[** for next / previous difference. The **scrollbar shows where the differences are**, so you can see at a glance which parts of a million-line file moved.
- Select within a column and **⌘C** to copy (rows that exist only on the other side are never mixed in).
- **Merge (new in v1.2)** — **click the → beside a difference** and the left side's version lands in the right, immediately (click again to undo; ⌥→ / ⌥← also work).
  The arrow means what it says: **the right side is what changes**. Write that result out with **View ▸ Compare (Diff) ▸ Save Merged Result As…**.
  **The two original files are never touched.** Push nothing across, and you get the right file back byte for byte.
- **Compare Formats (new in v1.12.3)** — View ▸ Compare (Diff) ▸ **Compare Formats** (⇧⌘F).
  For data pulled from a test environment and from production, where **the values differ by definition and
  the only question is whether the shapes match**. Digits collapse one for one and runs of letters collapse to one,
  so **rows that differ only in their values read as identical**, while `2026-08-19` vs `2026/08/19`,
  `007` vs `7` and `１２３` vs `123` **stay differences**. Kana and kanji collapse as values too, but
  **full-width punctuation and the ideographic space stay part of the shape**. It works from all four ways in,
  and **merging is locked while it is on** — same shape means different contents, so pushing one across would erase them.
- Diffing needs a 16-byte index per line — unlike viewing, that is real memory. Files too large for
  your machine are **refused with a reason**, never silently killed. Measured: 1 GB × 2 (8.7 M lines) in 5.4 s, 1.7 GB.

**Structured view (new in v0.6)** — read-only, toggled from View ▸ Structured View
- **CSV / TSV** aligned into monospaced columns; **NDJSON** projected into columns by key.
- **JSON** pretty-printed with indentation (new in 1.4) — key order and number formatting preserved,
  since it re-indents the original text rather than re-serializing.
- Column widths are fixed from a sample of the file, so **millions of rows format instantly** and
  don't jitter while scrolling. **East-Asian-width aware** — full-width Japanese columns line up.
  **While a filter is up, the widths are re-measured from the matching rows (new in 1.12.4)**, so a long
  value that only appears in the middle of the file is not cut once you narrow down to it (with many
  matches, 200 rows from each end are measured).
- **You can still grep it while it's on** — search, filtered view (live grep) and `tail -f` all keep
  working with the columns lined up, so you can narrow 5.8 million rows down to the matching ones
  and still read them as a table. Replace is the one thing that's refused while formatting is on:
  rewriting through a padded view would change something other than what you're looking at.
- **Fixed-width (new in 1.12)** — data with no delimiter at all is read through the column guides you
  placed below: **each boundary is a column**. Column names are the columns themselves (`1-8`). It is the
  one mode that cannot be detected from the contents, so if there is no definition yet it asks for one.
- **Pinned column names and draggable widths (new in 1.12.1)** — the column names stay pinned above the
  text, so three million rows down you can still tell what a column is. **Drag a boundary in that strip to
  resize the column**: only a guide line follows the mouse, and the text is rebuilt when you let go, so it
  stays responsive on huge files.
- Purely a display transform: it never modifies the file (saving keeps the original CSV/JSON), and a
  banner with a **Back to raw text** button is shown while it's on.

**Column ruler and fixed-width fields (new in 1.12)** — View ▸ Column Ruler (⌥⌘K)
- The tool for answering "which column does this field start at, and how wide is it" in fixed-width
  data. Delimited formats are handled by the structured view; **fixed-width records are not.**
- A ruler appears above the text, and **clicking a tick drops a vertical line** at that column (a column
  guide). **Guides can be dragged**, so nudging one by a single column doesn't mean deleting and replacing it.
- If you have the record layout, type it: **View ▸ Column Fields… (⇧⌥⌘K)** takes `1-8,9-14,15-40`
  (full-width digits, commas and dashes are accepted too, since specs get pasted that way). A definition
  that can't be read is never half-applied — the sheet comes back until it parses.
- **Definitions are remembered per file.** Reopen the file and it comes back with the same fields and ruler.
- Feed it straight into **Structured View ▸ Fixed-width** (above). Columns are counted in **display width**
  (full-width characters take two), not in characters. Wrapping is turned off while the ruler is up, since a
  wrapped line splits and the columns stop meaning anything.

**Lining text up by column (new in 1.12.2)** — draw a guide and the text becomes columns
- Every other field is tinted, so the record reads as a table straight away. **No reformatting happens, so it
  never becomes read-only** — fixed-width data is already aligned, so tinting is all it takes.
- **Tab** pads to the next field's column (text after the caret shifts there). **⇧Tab** takes the padding back
  (only spaces are removed, never your characters). **A tab character is never inserted** — one tab in a
  fixed-width file breaks every column the moment another tool reads it.
- **⌥Tab** applies the same layout to every remaining line. **With no guides yet it derives one from the
  content** (each field as wide as its longest value, same idea as `column -t`), so ⌥Tab works as the very
  first thing you press.
- **Drag a guide and the text follows** (re-aligned when you let go; ⌘Z if you didn't want it).
- **Every entry point stands on its own**: type then Tab / just press ⌥Tab / click the ruler / type
  `1-8,9-14,15-40` with ⇧⌥⌘K. Anything that touches columns brings the ruler up, so ⌥⌘K first is not required.

**JSON query (new in 1.4)** — View ▸ JSON Query… (⌥⌘J), on a JSON document
- Type a **jmespath-style expression** and the view is replaced by the result, live: fields and dotted
  paths (`a.b.c`), array indexes (`items[0]`, `items[-1]`), wildcard projection (`items[*].name`,
  `m.*`), and filters (`items[?age >= 30].name`, comparators `== != < <= > >=`).
- **Volatile and read-only**: the result is never saved; close the bar (Esc) to return to the original.
  Best for config and API-response JSON (small files); large logs use NDJSON above.

**Text toolbox (new in 1.5)** — the **Format** menu, acting on the current selection (one undo each)
- **Unwrap Lines (since 1.33)**: strips leading and trailing spaces and rejoins wrapped lines, keeping blank lines.
- **Toolbox (since 1.33, ⌥⌘T)**: the format operations in a small window you can keep open.
- **Case**: UPPER / lower / Title Case / tOGGLE cASE.
- **Encode / decode**: URL, Base64, and HTML entities (decoders leave invalid input untouched).
- **Line ops**: sort (ascending / descending), remove duplicate lines (keeps first-seen order),
  reverse, number lines, and **join / indent / outdent (added in 1.7.1)**.
- **Fix Decomposed Dakuten / Handakuten (new in 1.31)**: turns "か" + a combining mark (two characters, as in text pasted from a PDF or taken from a Mac file name) into "が" (one character).
  It composes only when U+3099 / U+309A follows a kana — no whole-text normalization, so characters unrelated
  to the marks (CJK compatibility ideographs, the Å sign, …) are left alone.
- **Filter Through Command… (⌥⌘R)**: pipe the selection through any shell command — `jq .`,
  `sort`, `sed 's/a/b/g'` — and replace it with the output. Runs off the main thread with a timeout.
- Works in **both panes**, so line ops and filters run on a selection inside a 10 GB file too (the dakuten fix works the same on a selection).

**Notice for decomposed dakuten (new in 1.31)** — on a Mac they look and search exactly like the composed form, so they go unnoticed
- The status bar shows **"Decomposed dakuten: N"** when there are any (hidden at 0; the count is shown for small files only).
- When you paste (or drag in) text that contains them, a **banner** appears at the bottom right.
- **It only tells you — it never rewrites the text.** Fixing is the Format-menu item above, your call.

**Appearance & sharing (new in 1.6)** — Preferences ▸ Colors
- **Preset themes**: System, Solarized Dark/Light, Monokai, **Dracula, Nord, Grass, Red Sands** —
  the body colors and the surrounding chrome (sidebar, gutter, status bar) move together.
- **Share your look**: export the whole appearance (theme, colors, font, layout) to a
  `.mreditortheme` file, or **Copy Link** — a self-contained `mreditor://` link that anyone with
  MrEditor can open to apply it in one click. Applying always asks first. No account, no server.

**Requests (new in 1.20.1)** — Help menu
- **Send a Request…** opens the GitHub request form with the version and OS already filled in;
  **See Request Status…** opens the [public list](https://mrktools.app/en/editor/requests/).
  A GitHub account is needed to send one.
- **Every request is answered within 7 days** — adopted, considering, or not doing — and
  **"not doing" always comes with the reason.** Adopted requests are named in the release notes.
  How it works: [`docs/REQUESTS.md`](docs/REQUESTS.md).

UI **localized in English and Japanese**.

## Install

Download `MrEditor-<version>.dmg` from [Releases](../../releases), open it, and drag
**MrEditor** to Applications.

**Runs on both Apple Silicon and Intel** (universal build).

**As of v0.9 the app is signed with an Apple Developer ID and notarized by Apple.**
No right-click, no `xattr` — just double-click it.

Or just build from source (below).

## Build & run

Requires macOS 13+ and a Swift toolchain (Xcode 15+).

```sh
swift build
sh scripts/make_app.sh debug          # wrap the binary into MrEditor.app
open .build/MrEditor.app --args "/path/to/big.log"
```

Generate test data (the `testdata/` dir is git-ignored):

```sh
python3 scripts/gen_testdata.py --encoding-set --out-dir testdata/   # UTF-8 / SJIS / EUC samples
python3 scripts/gen_testdata.py --size 10G --jp --out testdata/test_10gb.log
```

Build a distributable disk image (`.build/MrEditor-1.33.0.dmg`):

```sh
sh scripts/make_dmg.sh
```

## Performance (measured 2026-09-03, shipping 1.14.0, Apple Silicon)

On a 10.00 GB / 86,420,337-line Japanese UTF-8 log.

| Metric | Result |
|---|---|
| Time to first paint | **~100 ms** — ten runs gave 97–107 ms |
| Full background index | **0.5–7.4 s**, depending on how much of the file the OS still has cached (does not block display) |
| Seek to last line | 0.1 ms |
| The file's own pages | 9.1 GB resident, **0 bytes dirty** |
| App's own dirty memory | ~159 MB |

**Ranges, not best-of.** An earlier version of this table said 45–80 ms, which came from a single
good run. Re-measuring on 1.14.0 gave ~100 ms ten times over — and building **v1.7 from its tag and
measuring it on the same machine, the same day, on the same file gave 97–107 ms as well.** Nothing
regressed; the old number was optimistic. The figures above are what several runs actually produced.

The index time moves the most, and the reason is the page cache rather than the app: the first
open of a cold 10 GB file took 7.4 s, and repeat opens took 0.3–0.9 s. Either way the view is
usable immediately — the line count shows as an estimate until the index lands.

The last two rows are the honest picture, so read them together. The 10 GB you opened costs
nothing: it is mapped, not copied, and `vmmap` attributes **0 dirty bytes** to it — the resident
pages are file-backed and the OS can drop them whenever it likes. The app's own ~159 MB is window
backing store and the kernel page tables for a 10 GB mapping; none of it is your log. `ps` RSS
reads several GB while indexing for the same reason, and means just as little.

The 1.18 GiB / 5,816,535-row CSV opens in **52–60 ms** (five runs) with an index in 0.3–0.9 s.

Reproduce it yourself:

```sh
MREDITOR_TIMING=1 .build/MrEditor.app/Contents/MacOS/MrEditor testdata/test_10gb.log
# → first paint: 103.1 ms
# → index complete: 7.40 s (86420337 lines)   ← cold; repeat opens land under a second

vmmap $(pgrep -x MrEditor) | grep test_10gb.log     # → 10.0G  9.1G  0K  (vsize resident dirty)
```

## Roadmap

- **v0.1 — viewer** ✅
- **v0.2 — search, multi-term AND, regex, filtered view (live grep), `tail -f`, copy** ✅
- **v0.3 — multiple documents + sidebar, go to line, font zoom, recent files, case-sensitive search** ✅
- **v0.4 — editing & saving (any size), atomic writes, encoding conversion, EOL handling, new/save/save-as/revert** ✅
- **v0.5 — customization: font selection, display settings, color themes (editor + UI), sidebar close & unsaved markers** ✅
- **v0.6 — structured view: CSV/TSV column alignment & NDJSON field projection (read-only, any size)** ✅
- **v0.7 — session restore (unsaved drafts included), About panel fix** ✅
- **v0.8 — Finder integration, print/PDF export, update check, new icon, universal build, and a critical distribution fix (below)** ✅
- **v0.9 — signed with an Apple Developer ID and notarized by Apple; opens with a plain double-click** ✅
- **1.0 — the milestone: open and edit 10 GB files on a Mac, signed and notarized, opens with a double-click** ✅
- **1.0.1 — fixes data loss: an unsaved new document vanished when the app was launched by opening a file** ✅
- **1.0.2 — unsaved text is kept as its own draft file, written as you type: it survives a crash or force quit** ✅
- **1.0.3 — Go to line (⌘L) no longer fails silently when a Japanese IME is active** ✅
- **1.1 — Compare (diff): two files, two open documents, or against the clipboard — side by side, down to the characters that changed** ✅
- **1.1.1 — Compare Two Files now asks for one file, then the other. Before, it silently did nothing unless you ⌘-clicked both at once** ✅
- **1.2 — Merge: click the arrow next to a difference to pull it across, then save the result under a new name. The two originals are never touched** ✅
- **1.2.1 — Merge now follows the arrow: → pushes the left side into the right, and the right pane changes as you click. Before, it only remembered your choice and nothing moved on screen** ✅
- **1.3 — Compare with a URL (https): paste a link and it diffs what the web returns against the document you have open — a fourth way in, alongside two files, two open documents and the clipboard** ✅
- **1.4 — JSON: pretty-print a document from Structured View, and query it in place with a jmespath-style expression (⌥⌘J) — filter and project without touching the file** ✅
- **1.5 — Text toolbox (Format menu): case conversion, URL/Base64/HTML encode-decode, sort/dedupe/reverse/number lines, and Filter Through Command (⌥⌘R) to pipe a selection through any shell command — in both panes, so it works inside a 10 GB file too** ✅
- **1.6 — Appearance & sharing: preset themes (Dracula, Nord, Grass, Red Sands, …), plus export/import of your whole look and a self-contained `mreditor://` share link that applies it in one click** ✅
- **1.7 — Regex lookahead/lookbehind in search & replace, ANSI colors in logs (escape sequences colorized while viewing, stripped from the text), and window-wide background opacity (iTerm-style translucency)** ✅
- **1.7.1 — Join / Indent / Outdent added to the text toolbox (Format ▸ line ops, both panes)** ✅
- **1.8 — Line-number gutter and invisible-character display, caret line:column in the status bar; multi-cursor editing in the edit pane (⌘-click / ⌥⌘↑↓ / ⌘D), Split Lines and parameterized line numbering, and case-preserving replace (aA)** ✅
- **1.9 — AI error diagnosis, bring your own key: select a stack trace, press ⌥⌘E, and a floating panel explains what went wrong, the likely cause, and one next step (Anthropic / OpenAI / Gemini; the key stays in your Keychain)** ✅
- **1.10 — The answer streams in as it is written, instead of appearing all at once after the wait; the model is a dropdown you can also type into, and a Test Connection button proves the key, model ID and endpoint before you need them — a model that is not in the list can be typed in, and once it passes the test it joins the list. Failures now say what happened in your own language, with the provider's original text kept underneath** ✅
- **1.10.1 — ⌘F now works on ordinary files. Search and replace had only ever been built for the read-only large-file pane, so on anything under 8 MB — the files you actually edit — ⌘F just beeped and the menu item was greyed out. Go to Line (⌘L) was dead in that pane too, and Undo was shared across every document in the window** ✅
- **1.10.2 — OpenAI reasoning models (o4-mini, o3) were rejected outright: the request sent `max_tokens`, which those models refuse with a 400. Now it sends `max_completion_tokens`. The connection test also gave itself more room, because that limit covers reasoning *plus* the answer — a correct key could fail with an empty reply. And "the answer came back empty" now says so in your own language instead of English. Anthropic and OpenAI streaming are both verified against the real APIs now — the gap noted in 1.9 and 1.10 is closed** ✅
- **1.10.3 — Two things that only showed up on a 1.18 GiB CSV of every registered company in Japan (5,816,535 rows). The menu bar read "File · Edit · Format · View" in a Japanese UI, because those two menus were the only ones not going through the localisation table. And in Structured View the column widths were measured from the first 1000 rows alone, so a column that grew later got truncated — the row-number column showed `581…` near the end of that file. Widths are now sampled from both ends** ✅
- **1.11 — A toolbar, and the two places it exposed. Everything this app is for lived in menus and shortcuts, which means it did not exist for anyone who just launched it: the six defaults (sidebar, Structured View, Filter, Compare, Follow, AI diagnosis) are now the app saying what it is. Putting them on screen made two gaps visible, so both are closed. Filtered view (live grep) was large-file-only, so it was greyed out on the ordinary files you actually edit. And turning on Structured View killed search, filter and `tail -f` — the one operation you most want on a CSV was unavailable exactly when the CSV was readable. **You can now grep with the columns still lined up**, at any size** ✅
- **1.11.1 — The Structured View banner sat on top of the search bar, hiding the filter button, the match count and next/previous. Reported within hours of 1.11, and it was 1.11's own doing: making search work during Structured View meant both could be on screen at once for the first time, and I never moved either of them. Search was running the whole time — you just couldn't see it. The bar now sits below the banner, and the matching row is banded while formatting is on, so typing a query does something visible** ✅
- **1.11.2 — Fix it in another app and this one kept showing you the old bytes. Edit the file elsewhere, run `sed` over it, switch branches — the file changed and the open window said nothing. Open files are now watched: with no unsaved changes the new contents load in place, keeping your caret and scroll position. With unsaved changes nothing is overwritten — a banner says the file changed and lets you decide. A large file that only grew extends its index instead of being reopened, so a 10 GB log does not pay 8 seconds per append. It also closes a hole where text appended by another process vanished the moment you started editing (Follow mode had it too)** ✅
- **1.12 — Fixed-width data became countable. Delimited files open into columns in the structured view, but a fixed-width record got nothing: counting columns meant dragging a finger across the screen. A column ruler now sits above the text (⌥⌘K); click a tick to drop a line on a field boundary, and drag it to adjust. If you have the record layout, type it instead: `1-8,9-14,15-40` (⇧⌥⌘K). The definition is **remembered per file**, so reopening brings it back. Feed it into the structured view's **Fixed-width** mode and the records read as aligned columns, named by the columns themselves (`1-8`). Columns are counted in display width, so a line containing full-width characters keeps its guides where they belong** ✅
- **1.12.1 — Floating panels can be dragged, and the structured view got pinned column names. The search bar and the structured banner both float in the same top-right corner; 1.11.1 papered over it by pushing the search bar down, but adding one dodge per pair breaks as soon as there are more of them. Now you grab a panel and put it where you want, and it is remembered (View ▸ Reset Floating Panel Positions puts them back). The other half is the structured view: the columns lined up, but three million rows down you could no longer tell what a column was. **Column names are now pinned above the text**, and dragging a boundary in that strip **resizes the column** — a guide line follows the mouse and the text is rebuilt on release, so 400,000 rows stay responsive** ✅
- **1.12.2 — Drawing a guide changed nothing about the text, and reading it as columns meant three levels of menu. It ended at "I drew a line — so what?". **Fixed-width data is already aligned**, so tinting every other field turns it into a table with no reformatting at all — and without going read-only. On top of that, **Tab pads to the next field's column** and **⌥Tab applies the layout to every remaining line**. With no guides yet, ⌥Tab derives the layout from the content, so it works as the first thing you press. Drag a guide and the text follows. The tool no longer requires knowing the order of steps** ✅
- **1.12.3 — Put data from a test environment beside data from production and the values differ by definition; the only question is whether the date formats match. Diff called every line different and left nothing readable. Added **Compare Formats** (⇧⌘F), which collapses values and compares only the shape: rows that differ only in their values read as identical, while `2026-08-19` and `2026/08/19`, or `007` and `7`, stay differences. Merging is locked while it is on — same shape means different contents. Measured: on a 200,000-line CSV, the same rows with every value replaced compare as identical in 0.14 s. Also fixed something that had never worked: **menu check marks and greying out** (`validateMenuItem` was never called by AppKit). Which structured mode is on, and whether the column ruler is showing, are finally visible in the menu** ✅
- **1.12.4 — You could grep with the columns lined up, but the value you filtered down to was cut off. Widths were measured from the first and last 1000 lines, so a long value that only appears **in between** was never sampled: on a 45 MB, 3-million-row CSV, narrowing to the 59 `ERROR` rows left a 34-character column reading `con…`. Widths are now **re-measured from the matching rows** while a filter is up (200 rows from each end when there are many — 0.084 s measured on a 10 GB file). Also fixed small files showing an incoherent screen when the structured view was switched on while a filter was up: the text reverted to the unfiltered original while the column-name strip and the row count stayed as they were. The filter is now dropped before formatting (a small file has its text replaced by the formatted version, so the two cannot coexist)** ✅
- **1.12.5 — Filtering leaves you the matching line and nothing else, but investigation goes back and forth: what went wrong is usually in the line before, and how it fell over is in the line after. Without them you lost the context the moment you filtered, and had to switch the filter off and hunt by line number. **The lines around each match are now shown too** (`grep -C`). Type a number into the **`±` box** in the search bar, or press **⌥⌘] / ⌥⌘[** to open it one line at a time. It is a box with a number in it rather than a button or an icon — "±2" on screen tells you what you are looking at. Overlapping windows never repeat a line, and there are no separator rows: the gutter keeps the real line numbers, so the jumps are readable. It works the same on a 10 GB file and a small one, and with the structured view on, the context rows are measured for column width too. The one place it stays off is a drag on the time distribution — pulling in rows outside the span you selected would make the selection a lie**
- **1.12.6 — While you read something structured the point is to *narrow*, not to jump between matches — yet `⌘F` always opened as a plain search, spending a keystroke on the funnel every time. Worse was the round trip: moving to a pane that cannot filter (structured, JSON) dropped the toggle, and that drop was recorded as if you had switched it off yourself, so the intent died every time you went back and forth. **`⌘F` now opens the way you left it.** What is remembered is the intent; whether it can be applied is the pane's call. Nothing is applied while the search bar is closed — text narrowing with no bar in sight reads as an accident. Off by default, so `⌘F` is unchanged for anyone who never touches the funnel**
- **1.13.0 — The way in was blocked.** This is a tool for reading huge logs, and huge logs are rarely lying around as plain files: they are behind a pipe, or compressed. **`kubectl logs -f pod/api | mreditor` now pipes straight in**, and `.gz` / `.zip` are expanded before they open — decided from the bytes, not the extension, because a `.log` that is really gzip and a `.gz` that is really plain text both exist in the wild. A zip with several files asks which one you want, and never offers `__MACOSX/` or `.DS_Store`. Also **bookmarks** (`⌘B` to mark, `⌘;` / `⇧⌘;` to step between them): investigation goes back and forth, and you can hold one or two return points in your head before you start writing line numbers on paper** ✅
- **1.14.0 — The log you want is on a server.** `ssh host:/var/log/app.log` in **File ▸ Open Remote… (⌃⌘O)** opens it without downloading it: only the part you are looking at comes over, so a 10 GB file does not make you wait. It opens at the tail, where the incident is, and the line numbers are real (`wc -l` runs over there and one number comes back). **Filtering runs on the far side** (`grep -n`), so a match and its line number return without a single byte of the body crossing the wire — faster than scanning locally, because nothing is sent. Following the tail streams `tail -f` from over there and stops it when you stop, so no process is left behind on your server** ✅ (1.14.0)
- **1.15.0 — Japanese CSVs were slow.** They arrive as Shift-JIS with CRLF and quoted fields, and searching one **decoded every line into a `String` before matching — 26.2s on a 1.06 GB, 5.8M-line file**. A release build did not help: the cost was 5.8M string allocations, not our own code. **Now the search term is encoded into Shift-JIS and the bytes are scanned directly. 2.4s — 11x.** A trailing byte can look like ASCII, so a match only counts when it lands on a character boundary. **The search bar also tells you when it is done**: the count and the percentage move together while scanning, and the percentage disappears at the end. Before, the count replaced "searching" as soon as the first match landed, so it looked settled while it was still growing ✅ (1.15.0)
- **1.16.0 — Close the wrong tab a moment too soon, and the only way back was File ▸ Open, typing the path from memory.** **`⇧⌘T` reopens the file you just closed.** Closed documents are kept on a stack, most recent last; each press pops one and opens it, going further back the more you press. A document still untitled (never saved to a path) is not pushed — there is nothing on disk to reopen ✅ (1.16.0)
- **1.17.0 — Copy something new, and the one before it is gone.** Paste in the wrong place and the only way back was switching to whatever app you copied it from and doing it again. **Edit ▸ Clipboard History** (and an optional toolbar button) lists recent copies — pick one and it pastes right there. **Nothing is written to disk**, and anything a password manager marks concealed (`org.nspasteboard.ConcealedType`) is never recorded ✅ (1.17.0)
- **1.18.0 — AI diagnose already promised the key never leaves your Mac, but anyone unwilling to hand a key to the cloud at all still had nowhere to point it.** **BYOK now includes local Ollama** (Preferences ▸ AI) — pick it and no key, and no request, ever leaves the machine. Also added: **recent searches** in the search bar (pick a past query from a menu), and **Markdown/major-language syntax highlighting** (headings, emphasis, code, links; comments, strings, numbers, keywords — Python/Swift/JS/Shell/YAML/JSON/SQL/CSS/Java/PHP/Go/Ruby/Perl). Fixed a bug where reopening the search bar while filtering left Replace looking enabled when it silently did nothing — the read-only banner now says why ✅ (1.18.0)
- **1.33.0 — Format toolbox (⌥⌘T) and Unwrap Lines.** Format operations now sit in a small window you can keep open, and the Format menu is grouped into submenus. Unwrap Lines strips the leading and trailing spaces picked up by copy and paste and rejoins wrapped lines, keeping paragraph breaks (no space is inserted between Japanese characters). ⌘Z now removes the guides drawn by Align to Column Guides.
- **1.32.1 — Fix: `mreditor` started through its symlink (`/usr/local/bin/mreditor`) could not find the running app.** In 1.32.0, `mreditor --wait` returned "MrEditor has quit" at once, and `mreditor file` / `| mreditor` opened a second app instead of handing off to the running one. The running app is now found from the command's real path. **Help ▸ Use from Terminal…** also shows the `$EDITOR` setting.
- **1.32.0 — Use MrEditor as `$EDITOR`: `mreditor --wait`.** `git commit` and similar tools open the file in MrEditor and wait until you close the tab or quit MrEditor (`⌘S` alone does not release them). Closing without saving returns 0; bad paths and a crash return 1; `Ctrl-C` returns 130. A banner at the bottom left shows the caller is waiting.
- **1.31.1 — `mreditor file` in a terminal now hands off to the running app.** Until now, a second MrEditor started even when one was already running. If one is running, the file opens there and the window comes to the front; a bare `mreditor` just brings it forward. If the running app does not answer for 5 seconds, nothing is opened (so the same file is never opened twice) and the reason is printed.
- **1.31.0 — Fix decomposed dakuten / handakuten, and a notice when they appear.** Text pasted from a PDF or copied from a Mac file name can contain "が" as "か" plus a combining mark (two characters). It looks and searches the same on a Mac, so it goes unnoticed. Format → "Fix Decomposed Dakuten / Handakuten" turns the selection into single characters (characters unrelated to the marks are left alone). The status bar shows a count when the text has them, and a banner appears when you paste them. It only tells you; it never rewrites the text on its own (the count is shown for small files only).
- **1.30.0 — Apple Intelligence (Writing Tools) dedicated button, and inspector scrolling improvements.** Added a dedicated Apple Intelligence button to the toolbar. Select text and click it to bring up macOS 15 system Writing Tools to proofread, rewrite, or summarize on-device. Fixed scrolling in the right inspector (⌥⌘I) so all metadata and bookmarks remain accessible when contents exceed the window height. Streamlined the default toolbar by removing the compare button to sharpen the editor's focus.
- **1.29.0 — Automatic updates, and uneven CSV rows are easier to spot.** The app now checks for new versions on its own and updates in place from "Check for Updates…" (signature verified before anything is replaced; switch the automatic check off in Preferences). In the structured view, a banner now says "⚠️ N rows have a different column count" with previous/next buttons. Note: 1.28.0 and earlier still only point you to the release page, so install 1.29.0 by hand once.
- **1.28.0 — MrEditor and MrkEditor are now one app: MIT licensed, no paid edition.** Jumping to rows whose column count does not match, and fixing them in place in the structured view, used to be a MrkEditor feature. It is now part of MrEditor, for free. MrkEditor is discontinued.
- **1.27.0 — A right-hand inspector (bookmarks and file info), and Windows zip file names repaired.** Toggle it with ⌥⌘I: the Bookmarks tab lists marked lines with previews, the Info tab shows path, size, line count, encoding, line endings and more. Zip archives made on Windows with Shift-JIS / CP932 names now open with the names repaired.
- **1.26.0 — Resizable sidebar.** Drag the right edge of the sidebar to freely adjust its width (140 to 500 pt, clamped to 40% of the window width). Double-click the edge to reset to the default 200 pt. Your preferred width is automatically remembered and restored on launch and when toggling.
- **1.25.1 — Lighter tab names for unsaved documents.** The tab name taken from the first line (1.25.0) is now worked out by reading only that line instead of copying and splitting the first 1024 characters on every keystroke. The result is the same.
- **1.25.0 — Unsaved new documents are named after their first line.** A new, unsaved document used to be "Untitled", so a bunch of untitled tabs could not be told apart. The tab now takes the first non-empty line of its text (a line longer than 24 characters is cut with an ellipsis), and the sidebar and the title bar follow while you edit that line. An empty document stays "Untitled".
- **1.24.1 — Fixed how viewer settings are saved and applied.** The theme preset, background opacity, ANSI colors and the number of context lines around matches are now saved right after you change them, and changing the context lines is applied to viewers that are already open.
- **1.24.0 — Searching for a lone space matched nothing. Added a character counter.** Search terms are split on whitespace (`foo bar` matches lines containing both), so a single space became zero terms. A whitespace-only query is now searched for as the space itself (cross-file search too). Also added a **character count** to the status bar (per visible character, a newline counts as one; with a selection it shows "N of M chars selected") — handy for checking length before posting.
- **1.23.1 — Remote edit BSD/macOS compatibility.** Fixed an issue where replacing line 1 of a remote file caused a `head -n 0` illegal line count error on macOS and BSD SSH targets.
- **1.23.0 — Streamlining UI and focusing on high-performance editing.** Removed unnecessary analysis and AI menus and preferences, substantially simplifying the interface to focus purely on high-performance text editing. Added sound effect preferences (General > Sound Effects).
- **1.22.2 — Windows zip archives with Japanese file names and new text transforms.** Fixed an issue where zip archives created on Windows (using Explorer's built-in zip compression) had garbled file names and could not be opened due to CP932 / Shift-JIS encoding. Replaced the external unzip command with an in-process ZipReader that seeks headers and extracts streams directly. Also added new actions under **Format menu**: Remove Empty Lines, Extract Duplicate Lines Only, Convert Tabs ⇄ Spaces, and bidirectional UNIX timestamp ⇄ Date conversion.
- **1.22.1 — With MrEditor and MrkEditor both open, a stream piped into one opened in both.** The signal that hands a second `| mreditor` to the running window was shared by every app on the Mac. It now carries the app's bundle ID, so the stream goes only to the app you piped it into. No change when only one of them is running.
- **1.22.0 — `tail -f app.log | mreditor` showed nothing until the stream ended — which, for a log still being written, is never.** A pipe now **opens at its first byte and follows the tail**: press `⌘F`, type `ERROR`, switch on matching-lines-only, and only the ERROR lines stay while the log keeps flowing. Run `| mreditor` a second time and the stream joins the window you already have as a new tab, instead of starting another process. Following stops by itself when the input ends, and stream tabs are no longer put back at the next launch (only a frozen fragment would come back). The narrowing resumes from the last complete line, so a file that keeps growing is scanned only for the new part. **Help ▸ Use from Terminal…** shows the install command and examples. ✅
- **1.21.0 — The marks you made while narrowing had nowhere to be seen together.** You can now **click a line number to set or clear a bookmark** — it has been there since 1.13.0, but only through the menu or `⌘B`, so few people found it. A **bookmark button next to the funnel in the search bar** shows only the marked lines: search, mark, search again, mark, then look at just the marks. In that view a click on the gutter clears a mark but keeps the line; a double click removes both. Bookmarks set in a small file while a filter is on are now kept by their line number in the original file, so they stay right when the filter is lifted. ✅
- **1.20.1 — Asking for a feature meant hunting for a place to ask, with no way to know whether anyone would answer.** **Help ▸ Send a Request…** opens a GitHub form with the version and OS filled in, and **Help ▸ See Request Status…** opens a public list of every request and where it stands. **Every request gets an answer within 7 days** — adopted, considering, or not doing — and a "not doing" always carries its reason. Adopted requests are named in the release notes. ✅
- **1.20.0 — A remote file could be read but not fixed, and pointing at a folder gave an empty list.** **Remote lines are now editable**: double-click a line, edit, ⌘S. Only the edited lines travel — the far side overwrites in place when the byte length is unchanged, or rebuilds the file through a same-folder copy (after asking) — and **nothing is written if the line no longer matches what you opened**. **Pointing at a folder opens an expandable tree**, with a file-name filter to find and open a file; the same tree opens for local folders (**File ▸ Open Folder…**, ⌥⇧⌘O, and Open by Path with a folder). A missing, unreadable or special target now says so instead of showing an empty list. The remote window also remembers your last 10 connections (File ▸ Clear Remote Connection History), filters with a regular expression (`grep -E`), and keeps focus in the search field. ✅ (this release)
- **1.19.1 — Searching used to hide the surrounding text, and the search bar could not be placed outside the document window.** Search now keeps the full content visible and highlights matches. The search panel can be dragged beyond the document window using its grab bar. ✅
- **1.19.0 — A path copied from a terminal or an AI's answer had nowhere to go but File ▸ Open, retyped by hand.** **File ▸ Open by Path… (⌥⌘O)** takes a pasted path directly — surrounding quotes and `~` are handled — and opens a file in the editor. A folder has nowhere to go inside MrEditor, so it is revealed in Finder instead; no path-browsing UI was built for it ✅ (1.19.0)
- **later** — more analysis tooling

> **⚠️ Builds up to v0.7 do not launch on a Mac that downloaded them.**
> The `.app` bundle was never code-signed, so its signature seal was inconsistent and
> macOS killed the quarantined app on launch ("quit unexpectedly").
> **Fixed in v0.8.** The build is now **universal (Apple Silicon & Intel)** as well —
> previously it was arm64-only.
>
> **v0.8 launches, but needs a right-click → Open on the first run** (it is only ad-hoc signed).
> **v0.9 and later are signed and notarized, so even that is unnecessary.**

## Not yet

Syntax / log highlighting and deeper analysis tooling. Editing landed in **v0.4** — the piece-table
design keeps even a 10 GB file editable without giving up the fast, low-memory open that MrEditor
is built around.

## Contributing

Bug fixes, performance, viewing/editing/search improvements, and translations are welcome — see
[CONTRIBUTING.md](CONTRIBUTING.md). MrEditor is a fast viewer/editor for huge files, MIT licensed.

## License

[MIT](LICENSE) © 2026 TABATA Hitoshi

---

🇯🇵 日本語の README は **[README.ja.md](README.ja.md)** にあります。
