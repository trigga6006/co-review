# Build worker acceptance

Review the latest `ready` reply and its `candidate_tree`. A correlated `fix`
invalidates that snapshot. To accept, supply the reply ID, full tree ID and
one nonempty message using `-CommitMessage` or `-CommitMessageFile` (UTF-8).

```powershell
send-worker -WorkerId $id -Type accept -InReplyTo $ready.id `
    -CandidateTree $ready.candidate_tree -CommitMessageFile $messageFile
```

The host measures the whole repository against the pinned base with a private
Git index. Additions and deletions count, including tests and both sides of
renames. Zero disables only the line limit. Mode changes and empty files still
undergo path checks. Binary changes require `-AllowBinary` and are reported
separately. Changed gitlinks and incomplete measurements block acceptance.

Forbidden globs match complete repository-relative paths, case-insensitively.
Use either slash in a pattern. A leading slash is optional. `*` and `?` stay
within one component. A directory component `**` matches zero or more levels,
so `**/*.ps1` includes root files. A trailing slash covers the subtree.
If the last component has no wildcard, the pattern covers both the exact
path and everything beneath it, even without a trailing slash.

On Windows the read-only sandbox can permit writes. The host compares Git
candidate trees across planning, repair and finalization. **Ignored files
and transient changes that leave no Git-visible difference are outside this
guarantee.** Never place work in ignored paths.

For a policy violation, send a correlated `fix` with remediation instructions.
The limits remain in force. A plain `adjust` after a block requests a new
read-only plan. Integrity failures require inspection.

The host rechecks the accepted tree before and after read-only finalization.
The host uses the repository's normal Git configuration. A signing prompt or a hook that edits the message or staged files blocks acceptance.
Git runs normal commit hooks **in a detached preparation checkout** with
repository attribution. Hooks that require a named branch may fail. Only a
verified commit with the accepted tree, parent and message can advance the
worker branch. The final `done` reply includes `commit_sha`. On restart the
host reconciles the recorded preparation and branch without rerunning hooks.
Failed preparations remain in the pair directory for inspection.
They are registered worktrees of the source repository. After inspection, remove each with `git worktree remove <path>`.
