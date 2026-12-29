# Terminal labels and group membership across clients

## Design goal

**Herdrel must never modify another client's Core document.** Each client
owns its document schema and decides how to update it. Herdrel stores
explicit group membership only in its own document (`herdrel` by default).
Cross-client integration uses terminal labels and requires no access to
another client's document.

For example, a reader can map a Herdr App Space ID to the Herdrel group
`Backend`. Renaming that group to `API` updates Herdrel's membership and
the outgoing terminal labels. Herdrel never edits Spaces, Tabs or pane
layouts in the `herdr-app` document. Herdr App decides how to react to
any labels the user chooses to share.

| Component | Role |
| --- | --- |
| [Incoming label reader](configuration.md#reading-terminal-labels) | Supplies optional group and name fallbacks for live terminals. |
| [Outgoing label filter](configuration.md#writing-terminal-labels) | Transforms outgoing label changes using the contract from [#23](https://github.com/ChyuWei/herdrel/pull/23). |
| [Group operations](#group-operations) | Use the same membership as the views and pickers. |

## Ownership

Core owns terminal records, addresses and lifecycle events. Herdrel stores
explicit group membership in its own Core document, named `herdrel` by
default. Each group has a name and a list of terminal addresses. The
`herdrel.group` label mirrors membership and `herdrel.name` stores a
terminal alias. Emacs manages windows, buffers and layout.

Herdrel handles all I/O over its existing `hc connect` connection. Users
supply pure functions for the two directions. Both options default to
`nil` and work independently. Neither function performs RPCs, mutates
cached records or relies on a particular window.

Herdrel keeps a single level of groups. A terminal created by another
client can appear in a group without a background write. This needs no
desktop app, additional executable or persistent mapping table.

## Incoming label reader

`herdrel-label-reader-function` receives one cached **live** terminal
record, including its complete label set. It returns a property list with
optional `:group` and `:name` strings, or `nil` for no contribution.
The public helper `(herdrel-terminal-label record key)` looks up
a string key in that record without contacting Core.

Resolve each field independently. Use the first available value in each row.

| Field | First choice | Reader fallback | Final fallback |
| --- | --- | --- | --- |
| Group | Membership in the loaded Herdrel document | Reader's group | Ungrouped |
| Name | Nonempty `herdrel.name` alias | Reader's name | Core terminal name, then the usual display fallbacks |

Preserve the existing `herdrel.group` fallback while the document is
unavailable. Once the document loads, a missing membership alone never
causes Herdrel to consult that mirror automatically. A user can explicitly
choose it as a reader input. A stale mirror can then make a cleared group
appear again. A distinct external key avoids confusing the two sources.

Missing or blank results contribute no value. On an error or malformed
result, warn once per error type and reader definition, then use the
ordinary native result. Skip the reader for
finished records. A label event can refresh the visible group or name without
writing membership, calling the outgoing filter or triggering another event.

## Outgoing label filter

The existing `herdrel-label-filter-function` receives **action, address and
label changes**. The address is machine-qualified for remote terminals and
`nil` during creation. The changes contain only the keys in this request.
The function returns the full outgoing changes, potentially with several
key-value pairs. Returning `nil` keeps the original changes.

| Action | Native label changes |
| --- | --- |
| `create` | `herdrel.client`, `herdr.seen` and an optional `herdrel.name` |
| `rename` | `herdrel.name` |
| `set-group`, `rename-group`, `delete-group` | `herdrel.group` |
| `pin`, `unpin` | `herdr.pinned` |
| `mark-read`, `mark-unread`, `auto-read` | `herdr.seen` |

A grouped launch runs the filter for `create`, then for `set-group` after
Core assigns an address and the group document update succeeds. A group
operation runs it once per affected live terminal. A document-only change,
such as creating an empty group, has no label request.

On update, omitting a key leaves its stored value unchanged. An empty
string clears it. Preserve native changes when adding external keys and
mirror clears as well as assignments. The existing filter warns and uses
the original changes on error or invalid output. Use `herdrel-build-labels`
to preview a request without sending it.

## Group operations

All consumers use the same resolved group name. This includes the overview,
terminal completion, Switch search, group filters, restoration and buffer
names configured to include the group. Group pickers combine stored names,
including empty groups, with names resolved from live records.

**A group name has one meaning within Herdrel.** Equal names combine in
one group, including across machines. If two external teams called Backend
should stay separate, the reader can include the machine or project in the
returned name. The mapping also determines which terminals a group-wide
command can affect.

| Action | Effect on membership and labels |
| --- | --- |
| Browse, filter, open or restore | Resolve members from the cache. Restore attaches live terminals. None of these actions persists inferred membership. |
| Assign with `m` | Store the address in the chosen group, creating it if needed. Publish the group label through the filter. |
| Clear with `m` | Remove the assignment and send an empty group label through the filter. |
| Rename with `r` | Update the terminal alias through the filter. Leave group membership unchanged. |
| Launch or duplicate into a group | Record membership for the new terminal only. |
| Rename a group | Store the old group's members under the new name, including live terminals supplied by the reader. If the destination exists, keep its members and append the incoming members. |
| Delete a group | Remove the stored group if present and clear the group label on affected live terminals through the filter. Leave the terminals running. |

For a batch change, the [group write path](../herdrel-core.el) resolves
members **before** changing the document. It includes stored members and
live terminals supplied by the reader, deduplicated by address. A stale
`herdrel.group` label cannot pull in a terminal assigned elsewhere.

Each version conflict triggers a fresh document read. Herdrel rechecks the
selection and stops if the source group or its live membership changed.
Only after the document update succeeds or the desired state is confirmed
does Herdrel send label changes to the selected live terminals. Core
handles document and label writes separately. A failed label update warns
with the affected address. Check the latest state before retrying.

### Example across two clients

A phone starts `t1` and `t2` with `example.team=Backend`. The reader maps
that label to the group. The filter mirrors group changes to `example.team`.

| Step | Visible result | Stored Herdrel membership |
| --- | --- | --- |
| Open the list and restore Backend | Both terminals appear and can be attached | Neither address has been imported |
| Assign `t1` to Frontend with `m` | Frontend contains `t1`. Backend still contains `t2`. | Frontend contains `t1` |
| Rename Backend to API | The filter updates `example.team` on `t2` | API contains `t2` |
| Clear the group on `t2` | The filter clears the external label. The terminal appears ungrouped. | API remains as an empty group |

With only the reader enabled, clearing a native override can reveal the
external value again. This also applies to aliases and group deletion.
Herdrel never silently clears a user-selected external key.

### Herdr App compatibility

A user can map a Space to a group and flatten terminals from all its Tabs.
Two panes in a split Tab remain two independently operable terminals.
`herdr.space` and `herdr.tab` hold placement IDs. A user who needs readable
names must provide a mapping or use available display metadata. Replacing
an ID with an alias can change how another client places the terminal.

Herdr App v0.1.21 [checks for live terminals without a pane](https://github.com/herdrdev/herdr-app/blob/v0.1.21/src/window.rs#L2635-L2715)
and [can create a Tab from placement labels](https://github.com/herdrdev/herdr-app/blob/v0.1.21/src/window.rs#L6082-L6110).
It skips terminals that already have panes. Label changes alone therefore
provide no guarantee that an existing pane moves or a Space gets renamed.
Herdrel makes no client-specific layout changes.

## Acceptance checks

- Verify that group assignment, rename and deletion target only Herdrel's
  document. Check that other clients' document values and versions stay
  unchanged when exercising both hooks in isolation.
- With both hooks disabled, existing field resolution and label requests
  stay unchanged.
- A live terminal supplied only by the reader appears in the list, filter
  and restore picker. Repeated reads cause no integration writes.
- Cover field precedence, blank results, reader errors, finished terminals
  and an empty loaded document with a stale label.
- Exercise the two-client example with both hooks, then with just the
  reader. Verify clear behavior and overlapping group names.
- A failed group document write sends no corresponding label updates.
  A conflict cannot move a terminal reassigned by another client.
- Run integration checks in an isolated Core session. Keep live user
  terminals and client layout documents untouched.
