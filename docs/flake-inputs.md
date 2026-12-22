# Flake inputs

Root input commands work in any Git checkout with a `flake.nix`; they do not
require cluster outputs. Channel and machine commands require a configuration
flake whose outputs use `confctl.lib.mkConfctlOutputs`:

- inputs are normal flake inputs locked in `flake.lock`
- machines select “channels” via `inputs.channels`
- machines can override role→input mapping via `inputs.overrides`
- updates are performed by `confctl inputs ...` (or `nix flake lock --update-input ...`)

This document explains the model and the common workflows.

## Roles, inputs, and channels

A **role** is a named dependency such as:

- `nixpkgs`
- `vpsadminos`
- `vpsadmin`

A role is mapped to a **flake input name** via **channels**.

A **channel** is just a name like `production` or `staging` that selects a set of role mappings.

Example:

```nix
channels = {
  staging = {
    nixpkgs = "nixpkgsStable";
    vpsadminos = "vpsadminosStaging";
    vpsadmin = "vpsadminStaging";
  };

  production = {
    nixpkgs = "nixpkgsStable";
    vpsadminos = "vpsadminosProduction";
    vpsadmin = "vpsadminProduction";
  };
};
```

## `mkConfctlOutputs` flake skeleton

A minimal pattern:

```nix
{
  description = "my cluster config (confctl flake)";

  inputs = {
    confctl.url = "github:vpsfreecz/confctl";

    nixpkgs.follows = "nixpkgsStable";
    nixpkgsStable.url = "github:NixOS/nixpkgs/nixos-25.11";
    vpsadminosStaging.url = "github:vpsfreecz/vpsadminos/staging";
    vpsadminosProduction.url = "github:vpsfreecz/vpsadminos/staging";

    vpsadminStaging = {
      url = "github:vpsfreecz/vpsadmin/2026-02-19-flakes";
      inputs.vpsadminos.follows = "vpsadminosStaging";
    };

    vpsadminProduction = {
      url = "github:vpsfreecz/vpsadmin/2026-02-19-flakes";
      inputs.vpsadminos.follows = "vpsadminosProduction";
    };
  };

  outputs = inputs@{ self, confctl, ... }:
    let
      channels = {
        staging = {
          nixpkgs = "nixpkgsStable";
          vpsadminos = "vpsadminosStaging";
          vpsadmin = "vpsadminStaging";
        };

        production = {
          nixpkgs = "nixpkgsStable";
          vpsadminos = "vpsadminosProduction";
          vpsadmin = "vpsadminProduction";
        };
      };
    in
    {
      confctl = confctl.lib.mkConfctlOutputs {
        confDir = ./.;
        inherit inputs channels;
      };

      # Optional: configuration-repo dev shell
      devShells.x86_64-linux.default = confctl.lib.mkConfigDevShell {
        system = "x86_64-linux";
        mode = "minimal";
      };
    };
}
```

## Selecting channels on a machine

In machine metadata (typically `cluster/<name>/module.nix`), choose channels:

```nix
{ ... }:
{
  cluster."my-machine" = {
    spin = "nixos";
    inputs.channels = [ "production" ];
  };
}
```

Multiple channels can be combined; later channels can override roles from earlier ones.

## Per-machine overrides

To override one role for a single machine:

```nix
cluster."my-machine".inputs.overrides.nixpkgs = "nixpkgsMunin";
```

Per-machine overrides take precedence over every selected channel.

## Updating inputs

Inputs are flake inputs in `flake.lock`.

Common commands:

```bash
confctl inputs ls
confctl inputs update --commit <input...>

confctl inputs channel ls
confctl inputs channel update --commit '{production,staging}' vpsadminos

confctl inputs machine update --commit <machine> nixpkgs
```

- `--no-changelog` disables including `git log --oneline old..new` in the commit message.
- `--downgrade` is useful when you intentionally move to an older revision and still want the changelog direction to make sense.

`confctl inputs ls --json [input-pattern]` prints an array of rows with fields
`input`, `type`, `ref`, `rev` and `url`. JSON revisions are full locked revisions;
sources without a revision have `rev: null`. Input aliases use the same complete
`follows` resolution as other input commands. The default table still shows
eight-character revisions. An unmatched pattern produces an empty array.

## Guarded automated updates

Use `--forward-only` in publishing workflows to retain manually pinned commits
until the upstream branch contains them:

```bash
confctl inputs update --forward-only nixpkgs
confctl inputs update --forward-only --all
confctl inputs channel update --forward-only --commit --no-changelog \
  '{production,staging}' nixpkgs
confctl inputs machine update --forward-only --commit build.example.org nixpkgs
```

Options must come before positional arguments. The guard requires an existing
version-7 `flake.lock` tracked in Git and a clean tracked checkout and index.
Use a checkout with one writer. Cooperating guarded confctl updates use a
process lock; other tools must not write to the checkout concurrently.

Guarded updates require Nix 2.19 or newer, including
`--reference-lock-file` and `--output-lock-file` support. The transaction and
nested selection have been exercised with Nix 2.34.9. The packaged confctl uses
its bundled Nix; installing another Nix in CI does not necessarily change that
runtime. Unsupported flags or unmatched selectors fail without updating the
real lock. There is no fallback to an update in place.

Guarded commit messages describe only selected logical input paths whose attempts
accepted changes. Titles, revision summaries and Git logs omit skipped attempts,
unselected dependencies and aliases.
Selected paths with the same source and revision range share one Git log. If
only dependencies change, the message contains just a title naming the requested
inputs, such as `inputs: update vpsadminos`. `--no-changelog` omits all Git logs
while retaining selected revision summaries.

The Nix package starts confctl with its packaged Ruby gems and ignores inherited
`RUBYOPT` options for that Ruby process. It retains `RUBYOPT` and `BUNDLE_*`
environment variables for child commands, including Git hooks. User scripts
that explicitly load Bundler remain subject to their bundle configuration.

confctl resolves requested `follows` aliases to their terminal input paths and
deduplicates shared targets. For example, a root `nixpkgs` following
`vpsadminos/nixpkgs`, where `vpsadminos` follows `vpsadmin/vpsadminos`, updates
`vpsadmin/vpsadminos/nixpkgs`. It leaves both parent revisions unchanged.

confctl attempts selected terminal inputs in lexical order, once each. Aliases
that resolve to the same terminal input share one attempt. Nix generates each
complete candidate in temporary files beside the original flake, using the last
accepted lock as its reference. The guard checks only the inputs selected
by the command. `--all` selects the root inputs. Channel and machine commands
select the input names mapped to the requested roles. A selected alias protects
its resolved target. You can also name a nested input directly.

For example, if you pin a fix from a release branch while the tracked NixOS
channel is behind, confctl keeps your pin and continues with the other inputs.
Once the channel contains the fix commit, updates resume. If an upstream
project removes or rewinds one of its own dependencies, that change is allowed
unless you also selected that dependency. The update summary still reports
changes to dependencies.

At each step confctl checks every selected name against the last accepted lock.
If the only failures are older revisions, it skips the whole attempt and keeps
that lock as the reference. Divergent history, a changed source, a missing or
redirected selection, changed metadata at the same revision or unavailable
evidence stops the invocation. No temporary work is installed on failure.

After all attempts, confctl checks the selected inputs against the original
lock, rechecks local lock bytes, root `flake.nix`, Git HEAD, index
entries and tracked checkout state, then atomically installs once and commits
once when requested. An all-skipped or unchanged run preserves the exact lock
bytes and creates no commit. Summaries identify skipped attempts and their
blocking dependency revisions separately from final installed changes. A later
accepted attempt may advance a shared dependency involved in an earlier skip.
The deterministic pass can conservatively skip interdependent updates; it does
not search for the largest acceptable combination or retry skipped attempts.

Each selected Git revision must equal or be an ancestor of its replacement in
the same source. The guard supports `github.com` lock entries and generic
`type = "git"` entries, including `flake = false` inputs. Both require full
SHA-1 commit IDs. For generic entries, Git uses the locked repository URL over
HTTPS, HTTP, SSH, Git, FTP, or FTPS, or reads an absolute `file:///` URL.
For an absolute `file:/` URL, confctl adds the two slashes Git expects.
The installed Git must support the transport.

Put Nix options such as `ref` in the flake reference. Network URLs need a
repository path beyond the hostname. An SSH username may contain letters,
digits, underscores, dots, and hyphens and must start with a letter, digit,
or underscore. For SCP-style declarations, the guard uses the SSH URL that
Nix writes to the lock. Passwords, query parameters, fragments and custom Git
transport helpers are unsupported. The old and new lock entries must use the
same URL spelling, including the scheme or file URL form.

The guard checks ancestry with Git, using the same full repository mirrors
as changelogs. Public Git history needs no provider API token. Private
repositories use Git's ordinary authentication configuration. An inaccessible
repository is an evidence error. Nix resolves the candidate separately and
may use provider APIs through its fetcher.

Mirrors are stored in `${XDG_CACHE_HOME:-$HOME/.cache}/confctl/git-mirrors`.
Each directory is named by the SHA256 digest of its exact source URL, preserving
the existing cache layout and URL spelling. A cold comparison clones a full
mirror; a warm comparison reuses both exact commit objects when present and
fetches only missing full SHAs. A cold nixpkgs mirror can require substantial
disk space and time. Persist this cache between CI runs; a cache miss never
bypasses validation. `check-update` uses the same cache and may clone or fetch,
while leaving both supplied lockfiles and the checkout untouched.

A sibling lock file serializes initialization, fetching and reads for each URL,
including changelog reads. New mirrors are installed atomically after successful
cloning and validation. Existing shallow, partial, grafted, externally backed,
wrong-origin or malformed mirrors fail with the cache key in the error. They
are not automatically deleted, repaired or replaced; diagnose the reported
entry and arrange recovery separately. Cached objects must be exact commits,
not tags, trees or blobs. A negative ancestry result requires a successful walk
of both tips' complete commit-parent history. Missing history and Git failures
remain errors. Replacement objects and inherited repository redirection cannot
alter the proof.

The cache and ordinary Git configuration belong to the invoking user; this is
not protection against a hostile writer with that user's access. Older confctl
and manual Git writers do not honor the new lock. Reuse their full mirrors
sequentially, without concurrent old/new writers. Mirror locks are released
before commit hooks run. Changelog failures retain their existing soft error
behavior; they cannot turn a failed ancestry check into an accepted update.

For selected inputs, source, fetcher or extraction changes require manual
review. A change to locked attributes at the same revision also rejects,
including a changed `narHash`.
New root inputs in a check of all roots must contain supported immutable Git
sources. Unchanged unsupported sources may remain. Changed path, tarball,
indirect or other unsupported sources in scope fail with an evidence error.
The check does not prove that live path-source contents stayed unchanged.
Changing the original branch/ref declaration alone is not a source-content
change when the locked source is identical.

A rejection or evidence error leaves the original lock, index and HEAD
untouched by confctl. Nix failures, malformed candidates and unavailable ancestry
evidence stop the update. The guard also refuses candidates when Nix warns that
it used cached Git refs or GitHub metadata after a failed refresh.
Concurrent checkout changes stop installation and are left for the writer to
reconcile. A commit-hook failure after installation returns failure and leaves
the validated candidate in place; hook side effects are not rolled back.
Each invocation is a separate transaction: earlier local commits from a
multi-command job are not undone when a later invocation fails.

Exit status is `0` for accepted updates, unchanged sources and skipped behind
attempts, `3` for other known policy rejections, and `1` for missing or unsupported
evidence and tool errors. An unknown baseline input or a redirected alias is
a selection error and returns `1`. Independent forward inputs can be installed in the
same successful invocation as skipped inputs. Both nonzero statuses must stop
publication. `--downgrade` only changes changelog direction and cannot bypass
`--forward-only`. Unflagged manual updates and
`inputs set` retain their existing behavior for deliberate revision changes.

Ancestry preservation retains the pinned commit in history. It does not detect
later reverts, prove patch equivalence after a cherry pick, or establish software
compatibility. Keep the repository's existing tests. When a pin is ahead of or
diverges from its upstream branch, retain it until the branch contains it, or
make a reviewed manual transition. Do not fall back to an unguarded update when
the check fails.

### Check the final lock before publishing

Save the workflow's original lock outside the checkout. After commit hooks and
tests have run, export `HEAD:flake.lock` and compare that committed snapshot
against the same baseline. This checks the lockfile that Git will publish:

```bash
set -euo pipefail
baseline=$(mktemp)
cp flake.lock "$baseline"
confctl inputs update --forward-only --commit --no-changelog nixpkgs
# Run the repository's required checks here.
final_lock=$(mktemp)
git show HEAD:flake.lock > "$final_lock"
confctl inputs check-update --old-lock "$baseline" --new-lock "$final_lock" nixpkgs
# Publish only after every preceding command succeeded.
```

Pass the input names selected across the workflow after the two lock flags.
Use flake input names, including any selected aliases or nested paths. Each
name must exist in the baseline. With no names, `check-update` checks all
root inputs. Both modes check the lock structure and report the full diff.
An older revision of a checked input in the final lock returns exit status
`3`, even though the updater would have skipped that attempt. Acceptance
returns `0`. Selection, evidence and tool errors return `1`. The command does not invoke Nix, install a
lock or commit. It can run without confctl cluster outputs.

Use an ordinary non-force Git push after successful checks. If the target branch
moved, retry in a new checkout from a fresh baseline so a
concurrent manual pin is included in the next check. An ancestry check against a
stale local baseline does not establish safety against a changed remote branch.

## Nested inputs and `follows`

If input **A** depends on input **B** and you want the *top-level flake* to decide the revision of **B**, use `follows`.

Example (vpsadmin → vpsadminos):

```nix
inputs.vpsadminStaging = {
  url = "github:vpsfreecz/vpsadmin/2026-02-19-flakes";
  inputs.vpsadminos.follows = "vpsadminosStaging";
};
```

Because `follows` is per-input-name, you typically need separate inputs per environment (staging vs production) to pin independently.

## Source inputs and evaluation

Inputs used only as source directories may use `flake = false`:

```nix
inputs.myToolInput = {
  url = "github:example/my-tool/main";
  flake = false;
};
```

Path inputs and `follows` links are supported. `inputs` in machine modules maps
roles to selected source store paths; use it to import raw files.
`flakeInputs` exposes root inputs, and `inputsInfo.<role>.input` identifies the
selected root input for accessing flake exports. Raw sources have no flake
exports, and revision fields may be absent for sources without Git metadata.

Flake builds are pure by default. If existing `<nixpkgs>`-style imports require
NIX_PATH, set both `confctl.nix.impureEval = true` and
`confctl.nix.legacyNixPath = true`. `legacyNixPathMap` selects the role names
exposed with `-I`; machines with conflicting source paths build in separate
groups. This bridge does not provide a non-flake configuration backend.

The tool and configuration's confctl input must both include `moduleOptions`
support to use the option reference and `confctl ls -L`. That output evaluates
public confctl and cluster options, including `modules/cluster/default.nix`,
without building machine systems.
