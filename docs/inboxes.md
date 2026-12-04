# Repository inboxes

The **Inboxes** mode reads root `INBOX.md` files from RepoMan's existing repository
inventory. **All repositories** shows a grouped list; the sidebar narrows it to a
single repository without leaving Inboxes. This scope is independent of the
selected repository in Repositories mode. Traffic remains a separate GA4 view.
The Repositories sidebar retains Git activity and issue counts.

In Inboxes, sidebar rows show only the repository name and its number of open
inbox todos. Completed tasks are excluded from this count even when **All** tasks
are shown. The sidebar shows all repositories by default, sorted by most open
todos first, with repository names breaking ties. Choose **With open todos** to
hide repositories without open inbox tasks. Search applies alongside that filter.
The sort menu also offers
name order and ascending or descending order. These preferences are saved
separately from the Repositories sidebar. Counts update after completion, Undo
and inbox refresh. **No inbox** marks a repository without `INBOX.md`. A dash
marks an inbox that is loading or unavailable.

Tasks use the full content width, with no separate details pane. Long source
items show a compact first-sentence summary; expand a row to read its complete
original text and supporting notes in place. Expansion state survives tab changes.
Summaries affect presentation only: a checkbox still completes the entire source
item, and the app does not rewrite its wording or experiment history. Search
matches the complete repository names, task text and notes, including collapsed
content. **Open** hides completed tasks, **All** includes them, and **Starred**
shows only starred tasks, including completed ones. Search and repository scope
apply in all three views. Recently completed tasks stay visible in **Open** long
enough to inspect or undo the change. Each repository's **INBOX.md** link opens
the source in the default Markdown application.

Click the star to the left of a todo's checkbox to mark it for reference, or
click the filled star to clear it. Stars are saved locally in RepoMan and are
available for read-only inboxes.
They follow todos through completion and dragging. Editing a todo's title or
notes outside RepoMan can cause its star to stop appearing.

Select a repository and enter a title in **New todo…**. Press Return or click
**Add** to put an unchecked item at the top of its **Todos** list. RepoMan creates
`INBOX.md` when saving the first todo to a repository without one. It adds the
**Todos** section to an existing editable inbox if needed.

Drag the grip at the right of a todo to reorder it within its repository. A blue
insertion line shows whether it will land above or below the target row. The
complete task and its notes move together, and the order is saved to `INBOX.md`.
Reordering also works with search and the **Open** filter: other tasks keep their
relative order. Tasks cannot move between repositories or across headings.
VoiceOver exposes **Move up** and **Move down** actions on the grip. Read-only
inboxes do not offer a grip. **Undo** reverses the latest addition, completion
or reorder.

## Source format and coverage

Tasks are Markdown checkboxes under a level-two `## Todos` heading. Unordered
and ordered list markers, Unicode text, LF/CRLF endings and uppercase `X` are
supported. Notes following a task stay with that task until the next task or
heading. Notes sections, fenced examples and HTML comments are not interpreted
as actions. The renderer treats inbox contents as data and does not execute
repository code.

Discovery follows the same direct-child, primary-checkout inventory as the rest
of RepoMan. A missing inbox is reported separately from an unreadable or
unsupported one. Selecting or refreshing a repository only reads it. Inboxes
without tasks and searches without matches have separate empty states. Files must
be regular UTF-8 text of at most 1 MiB. Linked files or folders, hard-linked
files, and paths within detected Obsidian vaults are unavailable.

While the mode is visible, RepoMan refreshes inbox contents every five seconds.
It does not run repository issue scans or fetch Git remotes for this refresh.
Explicit refresh is available in the toolbar and through the normal Refresh
keyboard command. Editing-policy status is cached for up to a minute; every
write independently verifies the current policy.

## Editing and Undo

Explicit **Add**, checkbox, reorder and **Undo** actions write to the source file.
Inbox editing requires the inbox to be untracked and effectively ignored, with an
explicit `/INBOX.md` rule in the repository's root `.gitignore`. When creating an
inbox, RepoMan adds the rule to `.gitignore` if it is missing and verifies the
exclusion before saving the todo. Existing readable inboxes that fail the Git
checks are read-only. Git staging and tracking are untouched.

The writer checks the displayed revision and file identity, obtains a
nonblocking advisory file lock, and updates only the checkbox's single marker
byte. It preserves surrounding content, line endings, permissions and file
identity. Reordering writes the changed span of complete task blocks at the same
file size; headings, other sections and each position's trailing line endings
remain unchanged. Markdown that would change interpretation when moved is
rejected. Adding a todo stages a replacement that preserves the original
content and file permissions, then installs it atomically. The saved contents
are checked before reporting success. Undo restores the prior bytes only while
the exact saved revision remains current. Undoing the first todo in a newly
created inbox leaves a title-only `INBOX.md` and its ignore rule. On a detected
conflict, refresh and review the source before retrying.

Advisory locking coordinates cooperating writers; unrelated editors do not
necessarily use it. An uncoordinated simultaneous edit can still race with a
write. Reordering touches a larger span than a checkbox edit. The before/after
checks detect observed conflicts, and a conflict
requires reviewing the current source. This is not an exclusive editing lock
against every application.

Inbox completion records a user's checkbox decision. It does not verify that a
maintenance issue is fixed, run an agent, commit, synchronize or publish changes.
Repository inspection and the shared CLI retain their existing read-only
working-tree behavior.

## Development verification

Run `swift test` for parsing, additions, byte-preserving saves, reordering, source conflicts, Undo,
duplicate tasks and file-policy cases. Build the RepoMan scheme for native UI
changes. Run `bash Tools/verify-inboxes.sh` to exercise the store against
disposable repositories and verify adding, starring, tab navigation, completion and
drag reordering with Undo using illustrative data. Native drag checks require macOS event-posting
access and activate the disposable demo window. Set `REPOMAN_SCREENSHOT_DIRECTORY` to an existing ignored
directory for wide and minimum-window captures. This verification does not
query live GA accounts or edit monitored inboxes.
Run `bash Tools/verify-inboxes.sh --add-todo-only` to focus on the composer and
its save and Undo behavior.

Use `--demo --inboxes` to open the development app on the illustrative inbox
screen. Demo additions, stars, completions and reorders stay in memory.
