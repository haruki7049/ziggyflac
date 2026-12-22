# Contributing to ziggyflac

## Versioning and Releasing

### Versioning

This project follows [Semantic Versioning](https://semver.org/). The `version` in `build.zig.zon` is the single source of truth for the version, and the tag and the GitHub Release have the same name. Zig accepts only a full version (`0.1.0`, `1.0.0-rc.1`), so use `{major}.{minor}.{patch}` or `{major}.{minor}.{patch}-{preRelease}` and don't prefix it with `v`: `1.0.0`, not `v1.0.0`. Build metadata (`+...`) is not used.

#### Before 1.0.0 (`0.x`)

Semantic Versioning allows anything to change in a `0.x` version. Until 1.0.0, `minor` carries every change that a caller can notice, and `patch` carries the rest:

| Change | Release |
| --- | --- |
| Removing or changing a public declaration, a function signature, a type, or behavior that callers rely on (a pull request marked with `!`) | minor |
| Requiring a newer Zig minor version (`minimum_zig_version` in `build.zig.zon`) | minor |
| Adding a public declaration, a function, or a field with a default (`feat`) | minor |
| Adding a member to a public error set | minor |
| Fixing a bug without changing the documented behavior (`fix`) | patch |
| A change without an effect on the public API (`docs`, `test`, `refactor`, `perf`, `build`, `ci`, `chore`) | patch |

Adding a member to an error set breaks a `switch` over it that has no `else` prong, so it goes to `minor` as well.

Every `0.x` release is marked as a pre-release on GitHub, and so is every version with a pre-release part, for example `1.0.0-rc.1`.

#### From 1.0.0

The usual rules apply: a change in the first row above, or raising `minimum_zig_version`, is a `major` release; a `feat` or a new error set member is a `minor` release; the rest is a `patch` release.

### Releasing

A release is made by merging a change of `version` in `build.zig.zon` to `main`. A workflow (`.github/workflows/release.yml`) does the rest.

#### Before releasing

- The CI is green on the latest commit of `main`.
- Every change that should be in the release is merged, and the open issues are checked.
- The breaking changes are listed: pull requests marked with `!` or with the label `breaking change`.
- The migration guide is drafted when there are breaking changes (see "Migration guide").

#### Steps

1. Choose the version following the table in "Versioning". Use a pre-release version for a release candidate, for example `1.0.0-rc.1` (then `1.0.0-rc.2`, and so on).
1. Open a pull request that only changes `version` in `build.zig.zon`, and merge it.
1. The workflow reads the version and checks that it is valid. If a tag with that name already exists, it stops. Otherwise it runs `zig build test` and `zig build`, creates the tag on the merged commit, and creates the GitHub Release with the generated "What's Changed" notes. The release is marked as a pre-release for a `0.x` version and for a version that contains `-`.
1. Check the workflow run in the Actions tab, and check the new release.
1. Add the migration guide to the release when there are breaking changes.

A change of `build.zig.zon` that does not change `version` also starts the workflow. It does nothing when the tag of that version already exists. If no tag exists for the current `version`, as before the first release, the workflow releases that version.

#### Migration guide

For a release with breaking changes, add a section with the breaking changes and the migration steps to the release body. It is not stored in the repository.

1. Collect the breaking changes: the pull requests marked with `!` and the pull requests with the label `breaking change`. Read each pull request, because its description has the details.
1. An AI assistant drafts the guide, and the maintainer reviews it before it is published. For each breaking change it says what changed, who is affected, and how to migrate, with a before and an after example when a signature or a behavior changed. The changes that callers meet at compile time come first, then the changes in behavior.
1. Add the guide after the workflow created the release. The workflow writes only the generated notes, and these commands keep them. They write three files, so run them in a temporary directory outside the repository (`cd "$(mktemp -d)"`), or the files stay in the working tree as untracked files:

```bash
version=X.Y.Z # the version of the release, for example 0.2.0
gh release view "$version" --repo haruki7049/ziggyflac --json body --jq .body > generated.md
# write the reviewed migration guide to migration.md, then:
{ cat migration.md; echo; cat generated.md; } > body.md
gh release edit "$version" --repo haruki7049/ziggyflac --notes-file body.md
```

#### Undoing a release

If a release was created by mistake, delete it together with its tag, then fix the problem and merge a new change:

```bash
version=X.Y.Z # the version of the release to undo, for example 0.2.0
gh release delete "$version" --cleanup-tag --yes
```

Do not reuse a version whose contents may already have been fetched by others: publish the next version instead.

#### If the workflow fails

Open the failed run in the Actions tab and read the error.

- The version is not valid: fix `version` in a new pull request.
- The tests failed: fix the problem on `main` first.
- The tag or the release could not be created: check the workflow permissions in the repository settings (Settings, Actions, General) and the rules that protect branches and tags, because they can stop a workflow from creating a tag.

After fixing the cause, run the workflow again from the Actions tab on `main` ("Run workflow"). It does nothing if the version is already released.
