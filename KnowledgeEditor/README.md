# KnowledgeEditor

SwiftUI editor for version-1 expert rules and GSC source overrides on macOS, iOS and visionOS.
The host supplies a persistent `KnowledgeEditorSession`, bundled scripts and the active JSON package.
Optional validation and apply callbacks control activation; drafts can also be imported or exported.
The editor writes only `version`, `rules` and optional `scripts`. Back up custom packages before editing.
The host can attach dataset knowledge, a running script and line cursor, and a communication log with text/ZIP export.

Run the independent tests with `swift test --package-path Tests --filter KnowledgeEditorTests`
from the repository root.
