# Napu engineering specification

## Product overview

Napu is a native text and source-code editor for macOS 14 and later on Apple Silicon. It supports tabbed and split-pane editing, search across open documents, symbol navigation, Markdown preview and syntax highlighting for 17 languages. Users can open documents from the editor or with the `napu` command, including arrangements that open documents in separate panes.

Napu saves local recovery copies of unsaved text and restores the editing session at launch.

## Data safety

### Threat model

The recovery model covers process crashes, power failures, disconnected storage and concurrent launches. Only one Napu process can own the session directory at a time. An exclusive `flock` enforces that ownership.

The file system defines which names are equivalent. Napu creates new files exclusively so an equivalent name cannot be overwritten.

The session directory is reserved for Napu while it runs. The contract excludes external synchronization or editing of the session data and writes by another program between system calls of a single Napu operation. Changes that introduce path reservations, custom name comparison, volume binding for existing files, deferred restores or manifest rollback require a revision to this contract.

### File identity and volumes

An existing file at a tab's path belongs to the tab when its bytes match those last read, saved or restored by the tab. Matching content on a different volume satisfies the same condition. Opening a path that already has a tab returns that tab.

| Operation | Required behavior |
| --- | --- |
| Save an existing file | Compare the SHA-256 of the file actually displaced by the replacement with the tab's recorded digest. If they differ, restore the displaced file and show **File Changed on Disk**. |
| Rename and background checks | On APFS, matching inode, size and nanosecond timestamps can establish a match. Otherwise, compare SHA-256. Background checks skip hashing files larger than 10 MB. |
| Recreate a deleted file | The nearest existing parent must match the device and volume UUID last associated with the file. If the original volume supplied no UUID, compare the device number alone. Create missing folders after the check succeeds. Use **Save As** if the check fails. |

After reconnection, a large file can appear changed until Save or Rename verifies it. A collision in APFS metadata can allow Rename to move a different file on another disk. The move preserves its contents. Ignore obsolete volume-binding fields when reading older sessions.

### Replacing files on exFAT

Use an atomic exchange when the volume supports it. When it does not, move the original to a recovery backup, check that the destination is vacant and rename the complete replacement into place. This sequence keeps partially written contents from appearing at the destination.

A file that appears before the vacancy check survives. A file created by another program between the check and the final rename can be replaced. This interval is outside the threat model.

### CLI drafts for missing files

Preserve the path as entered. A second request with the same spelling reuses the draft tab. Different case or a directory symlink can lead to separate drafts, including drafts in different groups of the same layout.

At open time, record the path, device, inode and volume UUID of the nearest existing parent. The first Save uses the requested path only if that recorded path still identifies the same directory on the same volume. The current nearest parent, after resolving symlinks, must be that directory or a descendant on the same device. Intermediate directories may have been created since the draft opened.

Use **Save As** when those checks fail, including a redirected anchor, a link outside the anchor, a new mount on a different device or a reconnect that changes the device number. Use **Save As** for drafts opened while the destination volume was unavailable and for drafts restored from older sessions without an anchor.

Once the directory checks pass, create missing directories and create the file exclusively. Preserve any file with an equivalent name and report **File Already Exists** or **File Is Already Open**, as applicable. If directory creation fails partway, remove the empty directories made by that attempt.

### Writing a session and cleaning up copies

Give each edit a new draft copy name. Write each copy once through a temporary file, synchronize it with `fsync` and publish it by rename. Replace the session manifest with one rename after writing the copies it references. A crash leaves either the previous manifest or the new one.

Session writes reuse existing copies without rereading them. After publishing the manifest, delete only copies named by the previous manifest and absent from the new one. An interruption before cleanup can leave copies for manual removal. The next session write replaces any external changes to the manifest.

### Tabs at launch

Restore each tab during the current launch or remove it from the session with a message.

- A clean tab opens the current file at its path. If the original cannot be opened, use its recovery copy when one is available.
- If a clean tab has no usable copy and the file is missing, access is denied or the disk fails to respond within two seconds, remove the tab. Preserve the document on disk. A document on an unavailable volume can be reopened later from **File → Open Recent**.
- A draft tab restores text from its local copy. Check the original file in the background so a slow volume does not delay the draft.

### Unrecoverable draft copies

Verify each recovery copy against its recorded SHA-256 when reading it at launch. Move unreadable or modified copies to **Changed Copies**. If the user chooses **Later** when asked to restore a large copy, move it to **Postponed Copies**. In each case, remove the tab from the session and tell the user where to recover the copy. Apply the same rule to the backup of a clean tab whose original is unavailable.

If a move fails, tell the user where the copy remains. Exclude it from cleanup for the remainder of the run and omit it from the next session manifest.

## Editor and language support

### TextKit 2 editor

Both editor modes use native `NSTextView` with TextKit 2. Large File Mode controls syntax highlighting, wrapping and invisible characters. Unwrapped text must lay out the visible area promptly, and the end of documents taller than ten million points must remain reachable. Keep wrapping rules and long-line warnings because TextKit lays out entire paragraphs.

### Printing long lines

Measure lines in UTF-16 code units before starting print layout. When a line exceeds its limit, show **Can’t Be Printed** with the measured length, the limit and a suggestion to split the line.

| Line content | Maximum UTF-16 code units |
| --- | ---: |
| Supported plain characters, including tabs, Latin, Greek, Cyrillic, digits, punctuation and symbols through U+2BFF, when the selected font supplies the glyphs | 1,000,000 |
| Complex shaping or font fallback, including right-to-left scripts, direction controls, Thai, Devanagari, CJK, emoji and combining marks | 20,000 |

Allow 0.1 seconds for initial layout. If work remains, show cancellable progress and continue in roughly 0.05-second steps. A step can exceed its budget by one paragraph. Apply the character limits per line regardless of total document size.

### Tree-sitter grammars

Keep Napu's grammar lookup in the application and install the pinned upstream grammars through SwiftPods. Use one pinned SwiftTreeSitter dependency for Neon and the grammars. Compile the original CSS, JavaScript, Python and YAML parsers and scanners explicitly because their SwiftPM manifests can omit the scanner. SwiftPM builds the remaining grammars. Ship the upstream license notices with the application.

Use the upstream HTML, Python and YAML scanner sources as published. Report defects upstream and adopt fixes after upstream releases them. The pinned Python and YAML scanners have known bounds defects during serialization. The pinned HTML scanner has a known deserialization bounds defect. Keep the normal HTML scanner state test active and retain the seven regression scenarios awaiting an upstream fix. Enable those scenarios and run all eight tests after adopting the fixed revision.

## Distribution

### Apple Silicon only

Build the editor and its distribution variants for arm64. The minimum supported operating system is macOS 14.

### Updates with Sparkle

Use Sparkle 2 for direct distribution. Expose **Check for Updates** only when a valid HTTPS appcast and an EdDSA public key are configured. Obtain the user's consent for automatic update checks. Opening a document must work without network access.

Load Sparkle on demand. Application startup and command-line help must work without loading it. Keep updates disabled in ad hoc builds. Sign direct releases with Developer ID and include Sparkle's nested executables in signature verification. Verify the updater calls when upgrading Sparkle.

### Mac App Store build

Distribute the `NapuStore` variant in the Developer Tools category with App Sandbox enabled. The Mac App Store provides its updates. The Store variant omits Sparkle.

Persist security-scoped bookmarks for open documents and authorized folders. Request folder access when needed for atomic saves, Rename or opening command-line paths. Retain the folder authorization across relaunch.

Use the `com.wonderland.napu.open-request` type and the `.napurequest` extension for internal command-line requests handled by Launch Services. The sandboxed editor reads layout requests and checks paths. The terminal receives a reply after the requested open or close completes.

### MIT license

Napu is distributed under the MIT license. Wonderland holds the copyright. Include the copyright notice, the full license text and the third-party notices in the distribution.

The About window shows the application name, version and one copyright line, `Copyright © 2026 Wonderland`. Help opens the bundled command reference. License notices ship as resources outside the Help menu.

## Build and verification

Generate the Xcode project with `xcodegen generate` using SwiftPods 0.3.18 or later. Regenerate after adding application or test sources. Resolve dependencies at their pinned revisions and treat warnings in project code as errors.

Use the Napu scheme for arm64 Debug tests. Use temporary files and session directories. Keep test builds in Xcode's standard derived-data location to avoid Desktop access restrictions. Preserve the user's editing session, running copy of Napu and mounted disk images. Use `NSLog` to diagnose hangs where buffered output may be lost.

For each fix, document the failure scenario beside the change and add a regression test with a corresponding assertion message. Verify that the test fails when the bug is reintroduced. For a fix with several parts, temporarily revert each part separately and confirm that a regression test fails each time.

Acceptance coverage includes disk disconnection and replacement, matching metadata with different contents, draft path aliases and redirected parents, interrupted session writes, unreadable and postponed copies, highlighting and symbol navigation, long-line printing, both distribution variants and bundled notices.

Record the rationale and validation results for each change. Changes to approved behavior, accepted trade-offs or the threat model require approval from the project owner. Record the date and trade-offs for changes to this specification.
