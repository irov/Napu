<p align="center">
  <img src="https://www.wonderland-games.com/napu/assets/napu.png" width="104" height="104" alt="">
</p>

<h1 align="center">Napu</h1>

<p align="center">
  A native text and code editor for macOS.<br>
  Split your window, preview Markdown and pick up where you left off.
</p>

<p align="center">
  <a href="https://www.wonderland-games.com/napu/">Website</a> ·
  <a href="#build-from-source">Build from source</a> ·
  <a href="App/NapuHelp.md">Keyboard shortcuts</a> ·
  <a href="#command-line">CLI</a> ·
  <a href="#external-agents">MCP</a> ·
  <a href="https://www.wonderland-games.com/napu/#support">Support</a>
</p>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="https://www.wonderland-games.com/napu/assets/screenshots/markdown-preview.jpg">
  <img src="https://www.wonderland-games.com/napu/assets/screenshots/split-editor.jpg" width="100%" alt="Napu showing two panes side by side in a single Mac window">
</picture>

## Editing in Napu

- **Arrange tabs by dragging.** Reorder tabs along the bar, drop one on an edge strip to split the window, or drag past the strip to open a new window. Your selection and undo history travel with the tab.
- **Find your way through a file.** Jump to a symbol or Markdown heading with ⇧⌘O. Search every open tab with ⇧⌘F. Tree-sitter provides syntax highlighting for 17 languages.
- **Preview Markdown as you write.** Press ⌥⌘P to render the document beside its source. Remote images stay off until you enable them.
- **Edit large files.** Large File Mode scales back syntax highlighting and keeps the entire document editable.
- **Keep drafts local.** Napu saves recovery copies as you type, even for tabs you haven’t named yet.

## Build from source

You’ll need an Apple Silicon Mac running macOS 14 or later, Xcode and [Homebrew](https://brew.sh/).

```sh
brew tap swiftpods-org/swiftpods https://github.com/swiftpods-org/swiftpods.git
brew install xcodegen swiftpods-org/swiftpods/swiftpods

git clone https://github.com/irov/Napu.git
cd Napu
xcodegen generate
open Napu.xcodeproj
```

Choose the **Napu** scheme and press ⌘R. XcodeGen runs SwiftPods 0.3.18 or later to install the dependencies in the [Podfile](Podfile). Xcode resolves the remaining Swift packages on the first build.

## Command line

Choose **Napu → Install Command Line Tool…** to make `napu` available in your shell.

```sh
napu Sources/Application.swift --right Sources/EditorEngine.swift
git diff | napu
napu --wait README.md
```

The first command opens two files side by side. The second opens the current diff in a new tab. The last waits for the tab to close, which is useful when another tool launches your editor.

## External agents

Run `napu --mcp` as a stdio server from your MCP client. Scripts can use the same commands with `napu --api` and one JSON request per line.

Local access is off by default. Choose **Agent → Allow Local Access** to let programs running under your Mac account connect. Share a selection, a tab or a group of tabs. Review proposed edits side by side, accept individual changes and undo the result with ⌘Z.

[Sharing and reviewing changes](App/NapuHelp.md#external-agents) · [Command-line reference](App/NapuHelp.md#command-line)

## License

[MIT](LICENSE) © 2026 Wonderland
