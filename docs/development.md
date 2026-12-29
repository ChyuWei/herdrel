# Development and testing

Run the same checks as [GitHub Actions](../.github/workflows/test.yml) with a
module-enabled Emacs, Ghostel and its native module, Compat, Evil, Git, Vim,
`less`, and `hc` on your system. Pass package directories using `-L`:

```sh
test/check.sh -L /path/to/ghostel -L /path/to/compat -L /path/to/evil
```

The script checks byte-compiler warnings and Checkdoc diagnostics, then runs
all ERT files against the compiled code. It uses temporary XDG directories and
isolated Core sessions. The live dual-viewer test requires a Core that advertises
`size_control`. Check the ERT summary for skipped tests.

Run the graphical checks with absolute dependency paths in a desktop session
with graphical Emacs 29 or later.
The script starts a fresh Emacs, measures proportional text, dividers and
helper marks, and resizes the frame. It then creates two terminals in an
isolated Core session, switches from List to Agents, folds and expands a
section, renames an agent and opens its terminal with Return. Set `EMACS`
to select a particular graphical executable.

```sh
test/check-agents.sh -L /path/to/ghostel -L /path/to/compat -L /path/to/evil
```

CI runs on pushes, pull requests, manual dispatch and Mondays at 04:23 UTC.
Alongside the minimum and pinned configurations, it tests the latest Ghostel
release, the published Ghostel MELPA package and the latest Herdr Core
release one at a time. The run summary lists the resolved versions.

A failed scheduled or manual run on the default branch opens a tracking
issue. Further failures are posted to the same issue while it remains open.
Check the failed step for download or runner errors before diagnosing a
compatibility regression.

## Design and history

- [Architecture](architecture.md)
- [Function layers](function-layers.md)
- [Terminal labels and group membership across clients](terminal-labels-and-groups.md)
- [Implementation history](implementation-history.md)
- [VT backend evaluation](p0.1-vt-evaluation.md)
