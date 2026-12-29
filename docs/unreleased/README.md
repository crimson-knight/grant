# Changelog entries of the next release

A change that users notice brings one file here, named after its issue:
`465.md`, or `465-drop-table.md` when one issue has several.

```markdown
- #465: On Grant's SQLite engine, `DROP TABLE` fires the triggers of the rows
  that its foreign key actions change.
  - **What to check in your app:** ...
```

The text starts with `- ` and says what an app sees. Every further line is
indented by two spaces or starts the next entry, no line ends with a space, and
the file ends with one line break. `ruby scripts/changelog.rb check` tests this
in CI. An entry may name any Grant version: it is history once it is released.

`ruby scripts/changelog.rb release YYYY-MM-DD` moves the files into
`CHANGELOG.md` when a version is released; see [Releasing Grant](../RELEASING.md).
