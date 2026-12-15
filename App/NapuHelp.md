# Napu Help

## Files and tabs

| Command | Shortcut |
| --- | --- |
| New Tab | ⌘N |
| Open… | ⌘O |
| Close Tab | ⌘W |
| Reopen Closed Tab | ⇧⌘T |
| Save | ⌘S |
| Save As… | ⇧⌘S |
| Save All | ⌥⌘S |
| Copy Path | ⌥⌘C |
| Page Setup… | ⇧⌘P |
| Print… | ⌘P |
| Select Next Tab | ⌃Tab |
| Select Previous Tab | ⌃⇧Tab |

- Drop files onto the window to open them. Use **File → Open Recent** for recent files.
- Use the tab’s context menu to rename it, copy its path or show the file in Finder.
- Click the encoding or line endings in the status bar to set the format for the next save. Use **File → Reopen with Encoding…** to reread the file.
- Drag a tab left or right to reorder it. Drop it on another tab bar to move it, including between Napu windows.
- Drag a tab just outside the window to see a strip along each edge. Release on the highlighted strip to split, or drag past the strips and release when **New Window** appears. Press Escape to cancel.
- You can also drop a tab on an editor edge or use **View → Split Right** or **Split Down**. Drag the dividers to resize groups.
- **Print…** uses the current text, image or rendered Markdown preview. If Napu reports a line is too long to print, split that line and try again.

## Editing and navigation

| Command | Shortcut |
| --- | --- |
| Duplicate Lines | ⇧⌘D |
| Move Lines Up / Down | ⌥⌘↑ / ⌥⌘↓ |
| Toggle Comment | ⌘/ |
| Go to Line… | ⌘L |
| Go to Symbol… | ⇧⌘O |
| Zoom In / Out | ⌘+ or ⌘= / ⌘− |
| Actual Size | ⌘0 |
| Markdown Preview | ⌥⌘P |
| Settings… | ⌘, |

- Use **Edit → Indent Lines** or **Outdent Lines** for the selected lines. Click the indentation field in the status bar to change tabs or spaces for the current file.
- Use **View → Language…** to set the file’s language. **Go to Symbol…** filters symbols and Markdown headings in the current tab.
- Use **View** to toggle syntax highlighting, line wrapping and invisible characters. Set defaults for wrapping and invisible characters in **Napu → Settings…**.
- **Markdown Preview** opens beside the editor. Enable **Load web images in Markdown Preview** in Settings to load remote images.
- **Large File Mode** keeps the document editable and turns off syntax highlighting, symbol navigation and Markdown preview. The status bar shows when this mode is active or when Napu wraps long lines automatically.

## Find and replace

| Command | Shortcut |
| --- | --- |
| Find and Replace… | ⌘F |
| Find Next / Previous | ⌘G / ⇧⌘G |
| Use Selection for Find | ⌘E |
| Find All in Open Tabs | ⇧⌘F |

- Set **Match Case**, **Whole Word** or **Regular Expression** in Find and Replace. Turn on **In Selection** to limit the search and replacement to the selected text.
- **Find All in Open Tabs** groups matches by tab. Double-click a result or press Return to go to it.
- **Find → Replace All in Open Tabs…** prompts for confirmation and lists any skipped tabs. Undo a replacement in each affected tab with ⌘Z.

## Command line

If you downloaded Napu directly, **Napu → Install Command Line Tool…** makes the command available at `/usr/local/bin/napu`. In the Mac App Store version, choose **Napu → Command Line Tool… → Copy Command** to get the path to the bundled launcher. In the examples below, use that launcher path in place of `napu` if needed. The Store version can ask for folder access when opening paths from Terminal.

| Command | Action |
| --- | --- |
| `napu --help` | List command-line options. |
| `napu a.txt b.txt` | Open files in tabs. A missing path opens a draft. |
| `napu --columns a.txt b.txt` | Open one group per file in columns. Use `--rows` for rows. |
| `napu a.txt --right b.txt` | Split with the files after `--right`. Also accepts `--left`, `--above` and `--below`. |
| `napu --layout layout.json` | Apply a JSON layout. Pass inline JSON or `-` to read JSON from standard input. |
| `napu --wait a.txt` | Wait for the requested tab to close. The short form is `-w`. |
| `command \| napu` | Open standard input in an untitled tab. |
| `napu -- -notes.txt` | Open a file whose name begins with a hyphen. |

A layout uses `columns` or `rows` to arrange panes and `tabs` to group files. Use `select` to choose the active tab and `size` for a relative weight or percentage. Napu resolves relative paths from the layout file’s folder. For inline JSON or standard input, it uses Terminal’s current folder.

```json
{"columns": [{"tabs": ["a.txt", "b.txt"], "select": "b.txt", "size": "60%"}, "c.txt"]}
```

## External agents

An agent can read and search the text you share, including unsaved edits. It can also find symbols, reveal matches, arrange shared tabs, create unsaved drafts and propose changes for your review.

### Connect an MCP client

1. Add a server named `napu` in your MCP client and choose the **stdio** transport.
2. Set its command to `napu` and give it one argument, `--mcp`. If the client needs a full path, use `/usr/local/bin/napu` after installing the command, or use the executable path from **Copy Command** in the Store version. The client starts the command and exchanges messages over standard input and output.
3. Open that copy of Napu, choose **Agent → Allow Local Access** and confirm with **Allow Access**. Local access starts off each time Napu launches. Your client can discover the tools before you enable access.

If calls return `ACCESS_DISABLED`, check that local access is on and that the client’s launcher points to the same copy of Napu. Programs running under your Mac account can use the same sharing grants. An agent may send shared text to its provider.

### Choose what to share

Use the **Agent** menu or the **Agent** submenu in a tab’s context menu. A badge marks tabs with a shared selection or full-tab access.

| Command | What it shares |
| --- | --- |
| **Share Selection** | The selected text. Moving the caret keeps the shared fragment fixed. Editing the document ends access to that fragment. |
| **Share Tab** | The tab’s live text, including new edits. Moving the tab keeps access active. Closing it ends access. |
| **Share Tab Group** | The text tabs currently in the group. Share tabs opened there later individually or share the group again. |

If the agent’s list is empty or a tool returns `NOT_SHARED`, share the tab or selection and ask the agent to refresh its list.

### Review changes and reply

- **Review Changes** shows the original and the proposed text side by side. Use the arrows to move between changes. Choose **Edit Replacement** to revise a suggestion and **Preview** to compare it.
- Choose **Accept** or **Reject** for each change. For multiple changes, **Accept All** and **Reject All** become **Accept Remaining** and **Reject Remaining** once you’ve made a decision. When the review finishes, Napu applies all accepted changes as one Undo step. Use ⌘Z to undo and ⌘S to save. Closing an unfinished review discards it.
- Click a colored marker beside a line number to read an agent’s note in a shared tab. If the note includes a fix, choose **Review Fix…** to review it. Editing the document clears the old notes.
- In **Edit for Agent**, choose **Done** or press ⌘Return to return your edited text. Choose **Cancel** to discard the reply.

If Napu shows **Couldn’t Apply Changes**, use **Copy Proposed Text** to keep the suggestion or ask the agent to read the current text and propose a new edit.

### Stop sharing

Choose **Stop Sharing Tab** for one tab or **Agent → Stop Sharing All Tabs** for every tab. Turning off **Allow Local Access** or quitting Napu disconnects clients, revokes all access, closes pending requests and clears stored replies.

### Use the API from a script

`napu --api` exposes the same commands as MCP. Send one JSON request per line. Each request has an `id`, a `method` and optional `params`. Napu replies with the same `id` and either a `result` or an `error`.

```sh
printf '%s\n' '{"id":1,"method":"tools/list"}' \
  '{"id":2,"method":"napu_list_tabs"}' | napu --api
```

`tools/list` shows the available commands and their arguments. With local access enabled, `napu_list_tabs` lists the tabs and selections you have shared.

## Problem reports

Use **Help → Report a Problem… → Copy Details** to include the Napu version and Mac details in your report. If **Show Crash Reports** is available, use it to locate the reports in Finder.
