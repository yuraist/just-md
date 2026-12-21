# JustMD — Product Overview

A minimalist native macOS markdown editor. Like Microsoft Word, but for markdown — and nothing more.

## What it does

- **Open `.md` files.** Double-click in Finder, drag onto the app, or use `File → Open`. Also `.markdown`, `.mdown`, `.mkd`.
- **One window per file, with an optional library sidebar.** `File → Open Folder…` (`⇧⌘O`) adds a folder to the sidebar, which mirrors the real folders and files on disk and follows changes made in Finder. One library folder shows at a time; the picker at the top of the sidebar switches between them. Each note is a two-line row with its title (from the first heading), a relative date and a one-line preview. Top-level folders become section headers, deeper folders are rows you expand, and journal folders (`Journal/yyyy/MM/`) list the current month first, with month folders shown by name. Clicking a note opens it in the same window, and the window title shows the note's title and its folder. New notes, daily journal entries (`⌥⌘J`, named `yyyy-MM-dd.md`, placed in `Journal/yyyy/MM/` when the library has a `Journal` folder), folders, rename (Return), drag-to-move and Move to Trash (`⌘⌫`) all act on the real files. Notes sort by date modified by default. `⌃⌘S` hides the sidebar.
- **Autosaves.** Edits persist automatically — no `⌘S` required. File versions work via `File → Revert To ▸`.
- **Renders markdown inline, in one mode.** Headings, bold, italic, strikethrough, ==highlights==, links, footnotes, inline code, fenced code blocks with syntax highlighting, lists, blockquotes and front matter are styled as you type. Tables and images render as real tables and pictures in the editor; the source appears when the caret enters them. Checkboxes and bullets always render, and a click toggles a checkbox.
- **List editing.** Return continues a list, task list, numbered list or quote; Return on an empty item ends the list or outdents it; Tab and Shift-Tab nest items.
- **Images and media.** Drop or paste an image, video, audio file or PDF: it is copied into an `assets` folder next to the note and linked with a relative path. Videos and PDFs show a thumbnail; double-click opens the file.
- **Quick formatting.** `⌘B` wraps the selection in `**…**`. `⌘I` wraps in `*…*`.
- **Themes.** Five builtin presets (Follow System, White, Sepia, Gray, Black) plus custom presets with a six-color palette. Import/export `.justmd-theme` JSON files to share with friends.
- **Typography.** Serif / Sans / Mono font families, adjustable size (`⌘+` / `⌘−` / `⌘0`), line height, and reading width (the text column is centered when the window is wider).
- **Read mode.** `⇧⌘E` flips to a rendered page: real tables, checkboxes, inline images. Images next to the document need a one-time "Allow access to folder" (App Sandbox); the placeholder offers it.

## What it doesn't do (on purpose)

- No cloud sync — files live where you put them.
- No tabs — one window per file, like a real document.
- No tag system, no project management, no plugins.
- No outline/TOC, no split view, no preview-only mode.
- No Find & Replace (yet).
- No HTML export (yet). PDF: `File → Print…` → Save as PDF prints the rendered document.
- No mermaid diagrams or LaTeX (yet).

These are intentional MVP trade-offs. Some may ship in future versions, but the core principle stays: **one file, one window, one focused writing surface.**

## Design inspiration

- **Bear / iA Writer** — markdown markers kept subtle, not front-and-center.
- **Medium** — distraction-free canvas, reading-width bounded.
- **Pages / TextEdit** — document-based, autosave, Versions, native file associations.

## Keyboard shortcuts

| Shortcut | Action |
|---|---|
| `⌘N` | New document (asks where to save) |
| `⌘O` | Open file |
| `⌘W` | Close window |
| `⌘,` | Preferences |
| `⌃⌘W` | Show Welcome window |
| `⌘B` | Toggle **bold** for selection |
| `⌘I` | Toggle *italic* for selection |
| `⌘+` | Bigger font |
| `⌘−` | Smaller font |
| `⌘0` | Reset font size |
| `⌃⌘1` / `⌃⌘2` / `⌃⌘3` | Serif / Sans / Mono |
| `⌘`-click a link | Open in browser |
| `⇧⌘E` | Reading mode |
| `⌘F` | Find |
| `⌘P` | Print / Save as PDF |
| `⇧⌘O` | Open Folder in the sidebar |
| `⌥⌘J` | New journal entry |
| `⌃⌘S` | Show or hide the sidebar |
| Return (sidebar) | Rename the selected note or folder |
| `⌘⌫` (sidebar) | Move the selected item to the Trash |

## File formats

- **`.md`** and friends — plain UTF-8 text. Round-trips perfectly; your markdown stays as markdown.
- **`.justmd-theme`** — plain JSON, shareable. Contains a theme name, an optional author, a light palette, and an optional dark palette.

Example `.justmd-theme`:

```json
{
  "schema": 1,
  "name": "Nord Focus",
  "author": "yuri",
  "light": {
    "background": "#ECEFF4",
    "text": "#2E3440",
    "accent": "#5E81AC",
    "secondary": "#D8DEE9",
    "codeBackground": "#E5E9F0",
    "selection": "#88C0D0"
  }
}
```

Double-click a `.justmd-theme` file to import it into JustMD.

## Privacy

JustMD reads and writes only the files you open. No network activity, no telemetry, no accounts, no cloud services. Your writing never leaves your Mac.
