# Releasing Grant

## Checklist

1. Bump `version:` in `shard.yml`. `src/grant/version.cr` reads it through
   `shards version`.
2. Run `ruby scripts/changelog.rb release YYYY-MM-DD`. It moves the entry
   files of [docs/unreleased](unreleased/README.md) into a section
   `## X.Y.Z (YYYY-MM-DD)` of `CHANGELOG.md`, in the order of their issue
   numbers, with the `Minimum Crystal: A.B.C` line from `shard.yml`. Read the
   section, and put the entries that matter most to an app first.
3. Re-verify the feature statuses in `docs/parity/parity.json` against the
   PostgreSQL specs.
4. Run `ruby scripts/version_references.rb write` after `shards-alpha install
   --frozen`. It updates `CLAUDE.md`, runs `scripts/generate_parity.cr` for
   `docs/PARITY.md`, `src/grant/parity.cr` and the `docs/parity/X.Y.Z.md`
   snapshot, and ends with the check that CI runs on every pull request.
   `scripts/version_references.yml` lists the places. Commit the snapshot too.
5. Merge to `main` with CI green.
6. Tag the merge commit with an annotated tag and push it:

   ```sh
   git tag -a vX.Y.Z -m "Grant X.Y.Z" MERGE_COMMIT
   git push origin vX.Y.Z
   ```

7. When the release workflow below is green, build the tarball and its sha256
   file, then publish the GitHub release with both:

   ```sh
   git archive --format=tar.gz --prefix=grant-X.Y.Z/ -o grant-X.Y.Z.tar.gz vX.Y.Z
   shasum -a 256 grant-X.Y.Z.tar.gz > grant-X.Y.Z.tar.gz.sha256
   gh release create vX.Y.Z --verify-tag --title "X.Y.Z: SUMMARY" \
     --notes-file NOTES.md grant-X.Y.Z.tar.gz grant-X.Y.Z.tar.gz.sha256
   ```

   The notes hold the CHANGELOG section and a Verification block: the tag, the
   commit, the tarball's sha256, and the `shard.lock` checksum that
   `minecart install` records for `grant` in an empty app pinned to the commit.
8. Move the install pages to the release, and merge that as its own pull
   request:

   ```sh
   ruby scripts/install_pins.rb write vX.Y.Z
   ```

   `write` takes only the tag of the current version. That pull request runs
   the install-pages workflow (`scripts/install_pages.rb`), which follows each
   page from an empty folder at the new pin; merge it only when that passes.

   When `mysql` in `shard.yml` has moved, also update the crystal-mysql pins
   (`git grep -n -A1 'github: crimson-knight/crystal-mysql' docs`).

`.github/workflows/release.yml` runs on the tag. It publishes nothing; it
fails if any of these fails:

- the tag is `v` + the `shard.yml` version;
- `CHANGELOG.md` has a section for that version with a
  `Minimum Crystal:` line equal to the `shard.yml` floor, and no entry file
  waits in `docs/unreleased/`;
- every dependency in `shard.yml`, the drivers included, names one version
  that is published: its repository has the tag `vX.Y.Z`, on the commit that
  `shard.yml` pins. An app that asks for this Grant and for a driver by its
  version installs (`scripts/dependency_tags.rb`);
- the tag's exact commit passes the full `spec.yml` matrix, including both
  MySQL and PostgreSQL versions, both SQLite implementations, the four link
  checks, Windows, the floor version and the coverage check.

Run the first three checks locally before tagging:

```sh
SHARDS=shards-alpha scripts/crystal-floor.sh release-check vX.Y.Z
```

`SHARDS` names the program that installs the test app; it is `shards` when
unset. When a dependency has no tag yet, publish its release first: Grant's own
specs install it by commit and stay green without the tag. Git gives up a
repository that stays silent over HTTP for 60 seconds
(`GIT_HTTP_LOW_SPEED_TIME` sets another time), and `shards` asks three times;
the check then stops and names the dependency.

If the release workflow fails, fix `main`, delete the tag
(`git push origin :refs/tags/vX.Y.Z`), and tag again.

## The minimum Crystal version

`shard.yml`'s `crystal:` constraint (for example `">= 1.21.0, < 2.0.0"`) is
the only place the minimum is written. `scripts/crystal-floor.sh` reads it for
CI, so workflows never repeat the number.

Every pull request runs:

- **minimum-crystal** (required): installs exactly the floor version, then
  type-checks `src/grant.cr` and every spec group for SQLite, MySQL and
  PostgreSQL. A change to the floor also runs the six SQLite shares.
- **below-minimum** (informational): installs the latest patch of the minor
  version below the floor and expects Grant not to compile. If Grant does
  compile, the job warns that the floor may be higher than necessary.
- **formatting** also runs `scripts/crystal-floor.sh check-deps`, which fails
  if a runtime dependency declares a higher Crystal floor than Grant.

Every pull request runs Grant's own SQLite engine, the latest pinned MySQL
and PostgreSQL versions, all four link checks, Windows and lint. A change adds
the C SQLite or older server run of each database it reaches:

- a file under `src/` or `spec/` whose path or code names the database, before
  or after the change (comments do not count, deleted files do);
- all three for a file every database shares, or one that asks its adapter what
  the database can do;
- the `mysql` entry of `shard.yml` or `shard.lock` for MySQL, and the `db`,
  `beryl` or `mica` entry for all three.

`scripts/ci_matrix.rb` holds the rule and its words. A change to
`src/grant/sqlite_engine/` runs the whole suite on Grant's own engine, as every
pull request does. The second server version runs the same verified spec
programs in the same job. The six shares contain different groups and stay
separate.

Main, release branches, tags and workflow changes run the full matrix,
including coverage. A coverage regression on an ordinary PR can first appear
on main. A failed push or scheduled full run opens or updates one `main-red`
issue with the failed jobs and run link, even if main has moved on, unless
a newer main commit already passed the full matrix. Only a passing full
run on the current main commit closes the issue.

### Merging while main is red

Check **Main branch repair** on the current PR head. With no open
`main-red` incident the status passes. During an incident only a repair
that closes exactly that issue in this repository can pass. For incident
#42, put `Closes #42` in the repair description. Wait for exactly one
successful **Required test matrix** on that head. A mention, a manual
link, a skipped check or an earlier head supplies no repair proof.
Use a distinct head for the repair, since commit statuses are shared by
PRs at the same SHA. Resolve duplicate incidents before merging.

The main report workflow reads current GitHub records after it updates
the incident, after a human changes the incident, when a PR changes and
when its spec run starts or ends. It updates changed statuses without
rerunning tests. Both jobs use code checked out from main. An unreadable
incident or matrix blocks the affected heads. If the open PR list is
incomplete, the refresh exits with `Cannot read open main pull requests`
before publishing any status. Treat earlier statuses as stale. Check the
workflow log for the first line of the GitHub error, restore access and
rerun the refresh before merging. If the base of a PR changes, push a new head before
merging so the selector tests against the new base.

For rollout, wait for the first completed report after deployment.
Confirm every open PR into main has the status on its current SHA.
The existing merge command holds a head with a pending or failed
status. For the first incident, record the held head, the eligible
repair and the same held head after main goes green. A PR opened
during that incident also receives the current status. Leave the
ruleset in place for the maintainer to evaluate with that evidence.

### Release proof

A newer push can replace a waiting main run. Check the release commit itself:
`Required test matrix` verifies every selected job and the individual link
checks and server runs. The release workflow requires its proof output as
well as a successful full run on the tagged commit.

When code starts using a newer Crystal API, minimum-crystal fails. Then:

1. Find the first Crystal release that has the API (check its release notes,
   or `src/` of the crystal-lang/crystal tag).
2. Raise the `>=` bound of `crystal:` in `shard.yml` to that version.
3. Add an entry file in [docs/unreleased](unreleased/README.md) that names the
   API and tells users on older Crystal to upgrade or stay on the previous
   Grant release. The release writes the `Minimum Crystal: A.B.C` line.
4. Update the version in `README.md` (Requirements), `CLAUDE.md`, and
   `docs/getting-started/installation.md`.
