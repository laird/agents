# Maintaining this repository

Detailed rules for keeping the platform copies, skills and manifests in step.
`CLAUDE.md` gives the short version and links here.

## Parallel Maintenance Requirement

**CRITICAL**: This repository maintains two parallel implementations that MUST stay in sync:

| Platform | Directory | Guidance File |
|----------|-----------|---------------|
| **Claude Code** | `plugins/` | `CLAUDE.md` |
| **Antigravity** | `.agent/` | `GEMINI.md` |

**When modifying any workflow, command, or protocol:**

1. **Always update BOTH versions** - Changes to one must be mirrored to the other
2. **Check the mapping**:
   - `plugins/autocoder/commands/*.md` ↔ `.agent/workflows/*.md`
   - `plugins/modernize/commands/*.md` ↔ `.agent/workflows/*.md`
   - `plugins/modernize/agents/*.md` ↔ `.agent/rules/*.md`
3. **Verify parity** after changes: Both should have identical functionality
4. **Test both platforms** if possible before committing

**Key parallel files:**
- `/improve-test-coverage`: `plugins/autocoder/commands/improve-test-coverage.md` ↔ `.agent/workflows/improve-test-coverage.md`
- `/fix`: `plugins/autocoder/commands/fix.md` ↔ `.agent/workflows/fix.md`
- `/fix-loop`: `plugins/autocoder/commands/fix-loop.md` ↔ `.agent/workflows/fix-loop.md`
- `/full-regression-test`: `plugins/autocoder/commands/full-regression-test.md` ↔ `.agent/workflows/full-regression-test.md`
- `/review-blocked`: `plugins/autocoder/commands/review-blocked.md` ↔ `.agent/workflows/review-blocked.md`
- `/review-blocked-gui`: `plugins/autocoder/commands/review-blocked-gui.md` ↔ `.agent/workflows/review-blocked-gui.md`
- `/install`: `plugins/autocoder/commands/install.md` ↔ `.agent/workflows/install.md`

**Key parallel scripts:**
- `start-parallel-agents.sh`: `plugins/autocoder/scripts/start-parallel-agents.sh` ↔ `.agent/scripts/start-parallel-agents.sh`
- `join-parallel-agents.sh`: `plugins/autocoder/scripts/join-parallel-agents.sh` ↔ `.agent/scripts/join-parallel-agents.sh`
- `fetch-blocked-issues.sh`: `plugins/autocoder/scripts/fetch-blocked-issues.sh` ↔ `.agent/scripts/fetch-blocked-issues.sh`
- `add-blocking-label.sh`: `plugins/autocoder/scripts/add-blocking-label.sh` ↔ `.agent/scripts/add-blocking-label.sh`
- `approve-blocked-issue.sh`: `plugins/autocoder/scripts/approve-blocked-issue.sh` ↔ `.agent/scripts/approve-blocked-issue.sh`
- `reject-blocked-issue.sh`: `plugins/autocoder/scripts/reject-blocked-issue.sh` ↔ `.agent/scripts/reject-blocked-issue.sh`

**Shared commands (#150).** `/retro-apply` ships in both plugins from one source,
`plugins/modernize/commands/retro-apply.md`. `scripts/package-plugin-scripts.py`
copies it byte-for-byte to `plugins/autocoder/commands/retro-apply.md`
(`SHARED_COMMANDS`), `--check` fails on drift, and so does
`tests/test_retro_apply_shared.sh`. Edit the modernize copy and re-run the
packager; an edit to the autocoder copy is overwritten. Antigravity has one
namespace, so `.agent/workflows/retro-apply.md` serves both plugins and is kept in
step by hand. Script names in a shared copy do not seed the receiving plugin's
script package: they belong to the source plugin.

`.agent/scripts/` is a **generated mirror** (#153): `scripts/package-plugin-scripts.py`
fills it, and `tests/test_script_packaging.sh` fails on drift. Edit the plugin copy
and re-run the packager. The exceptions are the scripts listed as `local` for the
`antigravity` platform (`start-parallel-agents.sh`, `end-parallel-agents.sh`,
`regression-test.sh`, `idle-sentinel.sh`), which carry Antigravity adaptations and are still synced by hand.

**A package carries only what its platform needs (#648).** A script that leaves a
platform's derived set would otherwise stay in its package as a frozen old copy.
`--check` reports such a file as `EXTRA` and fails, and a sync deletes it. Exempt:
the Claude package (`plugins/autocoder/scripts` is a source, not a copy), files
without a `.sh`/`.py`/`.html` suffix such as READMEs, a platform's `local` scripts,
and the scripts it lists as `own`: package-only scripts with no source in either
pool, such as Antigravity's `watchdog-fix*.sh`. To keep a new package-only script,
add it to that platform's `own` list in `scripts/package-plugin-scripts.py`.

**A package with `worker-loop.sh` carries its loop adapters (#654).** The loop
sources `worker-loop-adapters/<agent>.sh` from its own directory, a path no script
names whole, so the reference walk cannot find it. The packager adds the adapters
of the agents a platform owns (by the `OWNER_PREFIXES` rule: `codex.sh` to Codex,
`claude.sh` and `grok.sh` to Claude) and everything they reference. A new
`worker-loop-adapters/<agent>.sh` ships to its platform with no packager edit.
`--check` reports a missing adapter as `MISSING` and another platform's as `EXTRA`.

## Testing against real agents

`tests/test_adapter_conformance.sh` checks every platform's package with stub
CLIs, on every suite run. Stubs cannot show that a real sandbox, flag parser or
prompt behaves as expected, so after changing a launch path also run the installed
CLIs (#652):

```bash
bash tests/test_real_harnesses.sh --run              # every installed harness, in parallel
bash tests/test_real_harnesses.sh --run codex grok   # only these
```

It starts real agents on your own logins and spends tokens, so without `--run` it
only prints `SKIP`. Each agent gets a disposable repository with a linked worktree
and the `file` backend, and fixes a one-line issue from claim to commit. The script
then checks the repository, not the agent's account of it, and prints a table:

- `pass`: every check held.
- `fail`: the CLI is installed and a check did not hold. A CLI that is not logged in
  fails, and the notes say so.
- `not-installed`: never counted as a pass.

Autocoder state, event logs and `HOME` are scratch directories; only the CLI's own
config directory is shared, for its login. The repositories are created under
`~/.cache/autocoder` (`AUTOCODER_HARNESS_ROOT`) because Codex's sandbox can always
write `/tmp`, which would hide a missing grant. `AUTOCODER_HARNESS_KEEP=1` keeps
them, with each agent's output. The Antigravity command line (`agy -p <prompt>`) has
not been tried against a real install; set `AUTOCODER_ANTIGRAVITY_FLAGS` if it
differs.

The `macos-portability` CI job runs the conformance test and a few others on macOS
with its bash 3.2. The merge pipeline is not covered there: it needs `flock` and
bash 4.

## Skill Packaging

`skills/` at the repo root is the source of truth, but a skill that lives only
there reaches **nobody**: each platform loads skills from its own plugin tree.
Every root skill must be mirrored into the plugin that ships it:

| root skill | Claude Code (byte-identical, enforced) | Codex (adapted) | Droid (adapted) |
|---|---|---|---|
| `skills/autocoder/` | `plugins/autocoder/skills/autocoder/` | `codex-plugins/autocoder/skills/autocoder/` | `.factory/skills/autocoder/` |
| `skills/improve/` | `plugins/autocoder/skills/improve/` | — | — |
| `skills/modernize/` | `plugins/modernize/skills/modernize/` | `codex-plugins/modernize/skills/modernize/` | `.factory/skills/modernize/` |

**Only the Claude Code column is byte-identical**, and it is the only one
`tests/test_skill_packaging.sh` enforces. The Codex and Droid columns are
*platform-adapted* copies maintained by hand: `.factory/` says "Droid" where the
root says "Codex", and both drop the `references/model-config.md` pointer. Copy
the root file over the `plugins/` mirror; **hand-apply** the same edit to the
Codex and Droid trees and re-diff afterward to confirm only those intentional
differences remain. Nothing machine-checks that, so an edit made only in
`skills/` silently never reaches Codex or Droid users.

Copies, not symlinks — plugin installation copies trees, and a symlink that
survives git may not survive the install. **Adding a new `skills/<name>/`
directory requires adding it to the `SKILL_OWNER` map** in
`tests/test_skill_packaging.sh`, or the suite fails.

Note that a command referring to `autocoder:references/<file>.md` resolves
against the *plugin's* skills tree, not the repo root, so such a reference is
broken until the mirror exists.


## Plugin manifests

**Plugin Metadata**: `.claude-plugin/marketplace.json` — there is no separate
per-plugin `plugin.json` for Claude Code. Each `plugins[]` entry is the manifest:
it carries the name, version, description, and a `source` pointing at
`./plugins/<name>/`, and **that entry is what the loader reads.** Verified: with
a marketplace entry at 9.9.9 and a nested `plugin.json` at 7.7.7,
`claude plugin details` reported 9.9.9. Nested `.claude-plugin/plugins/*/plugin.json`
files were removed for this reason — they were maintained by hand and read by nothing.

**Installation**: add this repo as a plugin marketplace, or clone it.

### Which manifest each platform actually loads

| Platform | Manifest it reads | Per-plugin manifest |
|---|---|---|
| Claude Code | `.claude-plugin/marketplace.json` | none — the marketplace entry *is* the manifest |
| Grok | the same `.claude-plugin/marketplace.json` (Grok reads it when `.grok-plugin/marketplace.json` is absent) | `plugins/<name>/.grok-plugin/plugin.json` (name and version; without it Grok installs the plugin as `<name>-<hash>`) |
| Codex | `.agents/plugins/marketplace.json` | `codex-plugins/<name>/.codex-plugin/plugin.json` (carries the version) |
| Droid | `.factory-plugin/marketplace.json` | `.factory-plugin/plugins/<name>/plugin.json` |
| Antigravity | `.agent/` (rules + workflows, no marketplace) | — |

`tests/test_manifest_versions.sh` asserts every one of these agrees on a version.

### Version Management

**CRITICAL**: a version bump must move **every** manifest together, or a platform
advertises a version it isn't shipping. The Droid marketplace once sat twelve minor
versions behind because only the Claude one was bumped.

1. `.claude-plugin/marketplace.json` — root `version` **and** each `plugins[].version`
2. `.factory-plugin/marketplace.json` — root `version` **and** each `plugins[].version`
3. `.factory-plugin/plugins/<name>/plugin.json`
4. `codex-plugins/<name>/.codex-plugin/plugin.json`
5. `plugins/<name>/.grok-plugin/plugin.json`

Both root marketplace versions must match; the update mechanism keys on them. Run
`bash tests/test_manifest_versions.sh` after any bump.

In the same release commit, fold the changelog fragments (#465):
`python3 scripts/fold-changelog.py --release <new autocoder version>`. Issue
branches add `plugins/autocoder/changelog.d/<issue>.md` instead of editing
`CHANGELOG.md`, so every branch adds its own file and none conflict on a shared
section. The script files each fragment's entries under their sections, closes
`## [Unreleased]` as the new version, opens an empty one, and deletes the folded
fragments. `--dry-run` prints the result without changing anything.

`python3 scripts/check-changelog-edit.py` enforces it: it fails a branch whose diff against
its merge base with `origin/master` adds or removes any line in a `CHANGELOG.md`, unless the diff adds a
dated version heading (the release fold). The failure prints the fragment path to create. The shell suite
runs it through `tests/test_changelog_edit_guard.py`, so the merge gate refuses a hand edit.

**Example workflow:**
```bash
# When updating autocoder from 3.5.0 to 3.6.0:
# 1. Update plugins[].version: "3.6.0"  (individual plugin)
# 2. Update root version: "3.10.0"     (marketplace version bump)
```

**Why this matters**: The marketplace update mechanism relies on the root version number to detect that new plugin versions are available. Forgetting to bump the marketplace version will prevent users from receiving your plugin updates.

