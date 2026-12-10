<!--
@license
Copyright (c) ggsuite

Use of this source code is governed by terms that can be
found in the LICENSE file in the root of this package.
-->

# gg do upgrade ocean stashes local changes

## Motivation

- `gg do upgrade ocean` brings every repository of the ocean to the state
  of its remote before it syncs which repositories exist
- Until now one ocean repository with local work stopped the whole run:
  a changed file, a stash or a feature branch, and nothing was updated
- The ocean is a mirror of the organizations, not a place to work in.
  Local work there is almost always left over by accident, and it should
  not keep the ocean from being updated

## Strategy

- Update with `RepoFreshness.updateAll(stashChanges: true)` from
  gg_multi_core
- Keep the local work instead of discarding it
- Stop only where the work cannot be put aside

## Implementation

- `UpdateOceanCommand` passes `stashChanges: true` when it brings the
  ocean repositories to their remote state
- Uncommitted and untracked changes are stashed and stay in the stash;
  `git stash pop` in the repository brings them back
- A repository on a feature branch is switched to its default branch and
  updated; the feature branch keeps its commits
- Stashes that are already there no longer stop the run
- Each repository it stashes or switches is named in a yellow line, e.g.
  `Stashed the local changes of ggsuite/gg_one`
- With `--dry-run` the command only reports `Would stash …` and
  `Would switch …`
- The README lists the stash in the description of `do upgrade ocean`

## Result

- `gg do upgrade ocean` runs through an ocean with stray changes
- The run still stops, naming every repository at once, when the default
  branch of a repository has commits that are not pushed: they cannot be
  stashed, and trashing such a repository later would lose them unnoticed

## Dependency updates

- gg_multi_core: `RepoFreshness` got the switch `stashChanges`, which
  stashes local changes, leaves a feature branch for the default branch
  and ignores existing stashes

## Tests

- A real ocean repository with a changed file is stashed, one on a
  feature branch ends up on main, and both are named in the log
- A dry run leaves the changed file in place and creates no stash

## Open Points

- The stashes stay in the ocean repositories until someone pops or drops
  them
