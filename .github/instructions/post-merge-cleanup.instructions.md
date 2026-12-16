---
description: 'Uninstall packages registered from a completed PR worktree, then remove that worktree and its local branch.'
applyTo: '**'
---

# Post-merge cleanup

Use this procedure when the user requests removal of a completed PR worktree. A request to reclaim build space alone leaves worktrees and branches intact.

## Verify the target before removal

Confirm the official PR is merged and match its work to the exact linked checkout, branch and HEAD in `git worktree list --porcelain`. For a squash merge, verify the reviewed content rather than relying on commit ancestry. Stop if the checkout is active, locked, contains another worktree or has work outside the merged change.

Inspect local changes, untracked and ignored files, and any submodule work before removal. Discard the completed task's generated logs, build outputs and branch records in place, without copying, archiving or backing them up. Preserve unpublished work and user data by leaving the checkout intact if anything is unrelated or uncertain.

## Release disposable packages

Use `Get-AppxPackage` to match `InstallLocation` to the exact checkout or a child directory using a full directory boundary. Leave unrelated packages untouched. If the user's regular installation depends on the checkout, or removing a package could lose personal settings or sessions, stop and report the dependency.

For each verified disposable test package, close its matching apps and run `Remove-AppxPackage` with its exact `PackageFullName`. Confirm removal before deleting the backing checkout. If package discovery or removal fails, leave the worktree intact.

## Remove the worktree and local branch

From another checkout, recheck the target and run `git worktree remove --force -- "<worktree-path>"`. This removes the verified checkout together with disposable artifacts. Confirm the folder and registration are gone before running `git branch -d -- "<branch>"` for its local branch.

Report what was removed and anything left behind. If Git refuses a step, report the blocker rather than escalating to a second force flag or deleting the folder by hand.
