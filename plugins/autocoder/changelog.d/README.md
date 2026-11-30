# Changelog fragments

An issue branch records its change here, never in `../CHANGELOG.md` (#465). Add
one file per issue, named for it (`465.md`), holding Keep a Changelog section
headings with the entries under them:

```markdown
### Fixed

- What changed, for whom, and the issue number (#465).
```

The file must start with a section heading. Sections: `Added`, `Changed`,
`Deprecated`, `Removed`, `Fixed`, `Security`. A fragment may use several. Because every branch adds its own file, parallel
branches no longer conflict on the changelog.

The release step folds the fragments into `CHANGELOG.md` and deletes them:
`python3 scripts/fold-changelog.py --release <version>` (Version Management in
`docs/maintaining.md`). Run it with `--dry-run` to preview the result.
