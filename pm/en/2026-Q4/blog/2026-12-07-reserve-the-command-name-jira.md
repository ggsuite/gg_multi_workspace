<!--
@license
Copyright (c) ggsuite

Use of this source code is governed by terms that can be
found in the LICENSE file in the root of this package.
-->

# Reserve the command name jira

## Motivation

- gg has a new command `jira`. A repository of the same name could not be
  told apart from the command on the command line.

## Strategy

- Add `jira` to the reserved command names, as for every other command.

## Reserved names

- `ggCommandNames` contains `jira`.
- A new repository may not be named `jira`.

## Open Points

- None.
