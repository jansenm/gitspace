# Agent and Workspace Integration — Future Ideas

**Status: future ideas, not a commitment.**

This document collects design ideas for using gitspace as the workspace layer for
agent harnesses and for parallel humans. None of it is required for gitspace to
be useful on its own. The standalone workspace manager comes first; agent
integration is an additional consumer of the same model.

## Why this exists

Parallel work is hard to see. Humans create worktrees, agents create worktrees,
and after a while nobody knows which directory belongs to which task, branch or
person.

Gitspace already solves the visible part for checkouts, workspaces, labels,
environment, status and cleanup. The ideas below extend that model to agent
harnesses without making gitspace depend on a particular harness.

The guiding sentence:

> The workspace is the unit of work, not the thread and not the agent.

## Principles

1. **Gitspace must remain useful without an agent harness.**
   Workspace creation, mirrors, worktrees, env, status, labels and cleanup are
   the product. Agent orchestration is optional.

2. **The workspace is the isolation unit.**
   A workspace contains one or more repository checkouts. A repository remains a
   child object for Git, permissions and status, but it is not the sandbox root.

3. **No hidden worktrees.**
   Every parallel task is a named workspace with an owner, role and state. A
   harness must not create invisible per-thread worktrees outside the inventory.

4. **Humans and agents share one inventory.**
   Both see the same workspaces. Ownership and permissions decide who may write.

5. **Code execution is explicit.**
   Setup hooks and builds execute code from a checkout. Trust and ref policy
   decide when that is automatic, explicit, or sandboxed.

## What already works standalone

- Mirror-based checkout and per-topic workspaces
- Project, workspace and repository environment layers
- `env`, `shell`, `direnv`
- Workspace labels, descriptions, status and paths
- `workspace ls --paths`, `ls --paths`
- Safe workspace and member removal
- Repository hooks with content trust and ref policy (adjacent work)
- Workspace environment files and `GITSPACE_*` context (adjacent work)

None of that needs an agent.

## The mismatch: repo vs workspace

Many agent harnesses assume:

```text
agent = one git repository
sandbox root = repository checkout
```

Gitspace assumes:

```text
agent / human = one workspace
workspace = 0..N repository checkouts
workspace root is not a git repository
```

A workspace looks like this:

```text
work/vemags/agent-login/
├── .gitspace.json        tool-owned
├── .env                  generated / read-only
├── .env.local            writable overrides
├── .envrc                generated / read-only
├── .envrc.local          writable local commands
├── api/                  git checkout, own branch
├── web/                  git checkout, own branch
└── docker/               git checkout, own branch
```

The agent sees one directory with several repositories. The harness needs to
change its unit from “repo” to “workspace with repo mounts”.

## Workspace roles

A role is a policy, not a branch type.

### Research

- Detached worktree at the current base commit of `main` or a release branch
- No branch, no push
- Read-only by policy
- Short-lived; cheap to recreate
- `GITSPACE_BASE` identifies the release line
- Light setup: no database, no Docker, no full build by default

Research does not need Git write access. `git log`, `git show`, `git grep` and
read-only status are enough. `GIT_OPTIONAL_LOCKS=0` avoids index refreshes.

### Implementation

- Explicit feature branch, one writer
- One workspace per work package
- Full setup: build tool, database, ports, containers
- Git write access is requested explicitly where the harness supports it
- `GITSPACE_BASE` and `GITSPACE_ID` drive isolated resources

### Review / human

- Detached worktree at a PR head or a separate branch
- Read-only, or a human-owned writable workspace
- Humans can read agent workspaces without taking them over

## Base workspaces and branch occupancy

Git allows a branch to be checked out in only one worktree. Therefore:

- Do not share one mutable `main` workspace between several agents.
- Do not use the branch name of a feature branch to infer a release.
- Create a detached research workspace per agent/research task at the current
  base commit.
- For implementation, create a feature branch per work package and keep one
  writer per branch.

A long-lived human `main` checkout can still exist. Research agents get their own
detached copies.

## Sandbox model

The workspace root becomes the sandbox root.

```text
Agent
└── Workspace (sandbox root)
    ├── repo api
    ├── repo web
    └── repo docker
```

Proposed default mounts:

| Path | Default | On explicit Git write |
| --- | --- | --- |
| Workspace root | writable | writable |
| `.gitspace.json`, generated `.env`/`.envrc` | read-only | read-only |
| `.env.local`, `.envrc.local` | writable | writable |
| Member checkout | writable | writable |
| Worktree gitdir `<mirror>/worktrees/<id>` | read-only | writable |
| Mirror common dir (`objects`, `refs`) | read-only | writable, with risk |
| Gitspace data/index | read-only or controlled | read-only or controlled |
| Everything outside the workspace | read-only | read-only |

## Git metadata in worktrees

In a normal clone, `.git` is a directory inside the checkout. In a gitspace
worktree, `.git` is a file pointing outside:

```text
api/.git  →  <data>/repos/<hash>.git/worktrees/<id>
```

Making the `.git` file read-only does not protect the real gitdir. Git write
permission must be resolved from:

```sh
git rev-parse --git-dir
git rev-parse --git-common-dir
```

The common dir is the mirror shared by all worktrees of that repository. A
privileged Git write can therefore affect other workspaces at the object/ref
level, even though branches are separate.

### Option A: shared worktree plus explicit Git write

- Fast, small, gitspace-native
- `allow_git` grants the worktree gitdir and (for commit/ref updates) the common
  dir
- Accepts that a trusted agent with Git write access can affect the shared
  mirror
- Suitable for trusted agents and explicit escalation

### Option B: private clone with alternates

- Each agent workspace gets a local clone whose `.git` is inside the checkout
- Objects can be borrowed read-only from the mirror via alternates
- Git writes stay local; no shared refs or worktree metadata
- Requires a new “owned clone” member type in gitspace
- More disk, different fetch/push/status behavior
- Sandbox-friendly; potentially the better long-term model for untrusted agents

Suggested split:

- Research → detached worktree, read-only
- Implementation → shared worktree with per-member Git write first
- Untrusted or fully autonomous implementation → private clone/alternates later

## Gitspace data in the sandbox

`gitspace status` and `gitspace ls` may write the index or status cache. A
sandbox that mounts the gitspace data directory read-only can make those commands
fail.

Options:

- The harness resolves environment and status outside the sandbox and passes the
  result in.
- Gitspace gains a real read-only mode that never writes the index.
- The data directory is mounted writable under a controlled policy.

Worker agents should not need to mutate gitspace state. Creating, removing and
labeling workspaces belongs to the orchestrator or human.

## Manifest and API

An agent needs a machine-readable description of its workspace:

```json
{
  "workspace": "vemags@agent/claude/mt4711",
  "root": "/home/me/work/vemags/agent-mt4711",
  "project": "vemags",
  "base": "release_7_5",
  "role": "implementation",
  "owner": "agent/claude",
  "members": [
    {
      "repo": "api",
      "remote_key": "github.com/acme/api",
      "path": "/home/me/work/vemags/agent-mt4711/api",
      "branch": "feature/agent/claude/mt4711",
      "git_dir": "/home/me/.../worktrees/1234",
      "git_common_dir": "/home/me/.../repos/<hash>.git"
    }
  ]
}
```

`remote_key` is the repository's immutable identity, not its fetch URL: a
`repo set-url` changes where the mirror fetches from and never changes this
field. A consumer that needs the address asks the index (`repo ls --json`),
not the workspace marker.

Possible interface:

- `gitspace workspace manifest --json`
- Extend `gitspace show . --json` with resolved git directories
- MCP server exposing list/create/status/setup/label/remove/claim
- Read-only environment resolution for sandboxes

The harness should consume structured JSON or MCP, not parse tables.

## Orchestrator

A possible flow:

```text
Ticket MT4711
  → orchestrator reads the ticket, chooses project and base
  → creates detached research workspace(s)
  → research agents gather context
  → creates an implementation workspace on a feature branch
  → implementation agent works
  → review workspace / human review
  → push / PR
  → destroy hooks, workspace removal
```

The orchestrator creates and destroys workspaces. Worker agents only work inside
their workspace. This keeps lifecycle and cleanup in one place.

## Metadata, ownership and leases

Short-term labels are enough:

```text
role:research
role:implementation
owner:agent/claude-1
owner:human/mjansen
ticket:MT4711
state:active
state:review
```

Useful commands:

```sh
gitspace workspace ls --label role:research --json
gitspace workspace ls --label owner:agent/claude-1 --paths
```

Longer term, typed workspace fields would be better:

- `owner`
- `role`
- `state`
- `ticket`
- `lease_until`
- `parent_workspace`

Labels are the pragmatic first step. Typed fields make scheduling and orphan
detection easier.

Hooks and environment should also see the role/labels, for example
`GITSPACE_ROLE` or `GITSPACE_LABELS`, so research setup can stay light while
implementation setup starts databases and containers.

## Cleanup

Gitspace can only clean up what it created. That is the main advantage over
harness-owned worktrees.

Possible future commands:

```sh
gitspace workspace done <workspace>
gitspace workspace prune --owner agent/... --older-than 7d
```

Safety checks before removal:

- workspace is clean
- branch is pushed or merged
- no unmerged local-only commits
- destroy hooks succeed
- explicit confirmation or `--force`

A harness must not blindly delete directories. T3-style hidden worktrees are the
anti-pattern; visible gitspace workspaces with safe teardown are the goal.

## The T3 lesson

T3’s worktree strategy is thread-owned and harness-private:

- `workspaceStrategy: worktree` creates its own checkout
- worktrees remain after thread deletion
- gitspace cannot see or clean them
- `existing_worktree` might bind a known worktree, but only within T3’s project
  model

Gitspace is not directly compatible with T3’s worktree strategy. It is compatible
with T3 in `root` mode when a human creates the workspace first and agents work
in the existing checkout without creating their own worktrees.

The general lesson: do not let the harness own hidden worktrees. Let it own
scheduling and communication; let gitspace own workspace lifecycle.

## Possible phasing

1. **Standalone foundations**
   - workspace manifest JSON with member paths and git dirs
   - role/labels exposed to env and hooks
   - detached research workspaces
   - `workspace done` / safe prune

2. **Harness interface**
   - MCP server for workspace operations
   - typed metadata and leases
   - events or polling for workspace state changes

3. **Sandbox integration**
   - per-member Git write escalation
   - private clone/alternates for untrusted implementation workspaces
   - read-only gitspace mode or precomputed status/env

Each phase must remain useful without an agent harness.

## Non-goals

- Gitspace will not implement a specific agent protocol.
- Gitspace will not create hidden thread worktrees.
- Gitspace will not automatically execute untrusted PR code.
- Gitspace will not become an orchestrator, scheduler or messaging system.
- Gitspace will not require an agent harness to be useful.

## Open questions

- Should ownership, role and state be labels first, or typed workspace fields?
- Research: one detached workspace per agent, or one read-only base workspace
  with isolated build directories?
- Implementation with multiple agents: one writer per branch plus separate
  branches, or private clones per agent?
- Is shared-mirror Git write acceptable for trusted agents, or should agent
  workspaces always use private clones/alternates?
- Should gitspace expose MCP directly, or only a stable JSON CLI?
- How should a harness tell gitspace “this workspace is done” without giving the
  agent removal rights?
