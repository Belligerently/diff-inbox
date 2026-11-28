# Diff Inbox

A native Linux pull request inbox for maintainers. Review changes, check CI, and merge pull requests across GitHub repositories and organizations. Built in Ruby with GTK3, with Void Linux as the first packaging target.

## Run on Void Linux

Signed XBPS packages are available for Void Linux x86_64 and AArch64 with glibc.

```sh
sudo xbps-install -S --repository=https://repo.belligerently.dev diff-inbox
```

On first install, check that XBPS shows the signing key fingerprint `05:40:c5:3d:10:68:9f:16:b3:11:2a:f7:1e:b4:b2:7f` before accepting it. To receive updates through XBPS, save the [repository configuration](https://repo.belligerently.dev/void-pkgs.conf) to `/etc/xbps.d/void-pkgs.conf`.

Run `diff-inbox` for the live GitHub inbox or `diff-inbox --demo` for the offline demo. The package includes the pinned Ruby gems. Install `github-cli` separately for live browser sign-in.

The source archives for the published package include the build recipe and bundled dependency sources.

- [AArch64 source archive](https://github.com/Belligerently/void-pkgs/releases/download/diff-inbox-0.1.0_1/diff-inbox-0.1.0_1-source.tar.xz)
- [x86_64 source archive](https://github.com/Belligerently/void-pkgs/releases/download/diff-inbox-0.1.0_1/diff-inbox-0.1.0_1-x86_64-source.tar.xz)

### Build the XBPS package

From a checkout on Void, install the build dependencies and run the package builder. Build on the architecture you’ll install on because several gems contain native extensions.

```sh
sudo xbps-install -S git ruby ruby-devel base-devel pkgconf gtk+3-devel gobject-introspection libgirepository-devel cairo-devel libffi-devel
sh packaging/xbps/build.sh ./xbps-repo
```

The builder resolves the pinned gems from `Gemfile.lock` and writes the package and XBPS index to `./xbps-repo`.

Pushing a release tag such as `v0.2.0` runs the [XBPS workflow](.github/workflows/xbps.yml). Each architecture builds on a native runner, installs the package into a fresh Void container, and runs the demo with networking disabled. Download the unsigned `.xbps` file and architecture index from each successful job’s artifacts. Sign the packages and update the public XBPS repository locally.

### Run from source

Use Ruby 3.4 or newer. Install the GTK3 and native gem build dependencies with your normal XBPS privileges.

```sh
sudo xbps-install -S git ruby ruby-devel base-devel pkgconf gtk+3-devel gobject-introspection libgirepository-devel cairo-devel libffi-devel
git clone https://github.com/Belligerently/diff-inbox.git
cd diff-inbox
bundle install
bundle exec bin/diff-inbox --demo
```

The demo opens a two-repository inbox with sample pull requests, text patches, and CI results. It works without GitHub CLI, GitHub credentials, or network access once the Ruby dependencies are installed.

## Sign in to GitHub

For browser sign-in, install GitHub CLI if `gh` is missing. On Void Linux, the package is `github-cli`.

Run `bundle exec bin/diff-inbox` to open the live inbox. The app reuses the active GitHub CLI session, if available. Otherwise, choose **Sign in with GitHub**, copy the one-time code, and open GitHub using the dialog. Authorize GitHub CLI in the browser and return to the app. In **Repositories**, type comma-separated `owner/repo` values and press Enter or click **Refresh**. To pick from a list, open **Choose** next to the field. Signed-in users can search repositories they own or can read and write. Check or uncheck entries and click **Apply selection** to update the inbox. The demo lists its two sample repositories locally.

GitHub CLI handles credential storage and renewal. It uses the system credential store when available and can fall back to its own configuration file. The app requests the account’s current token from GitHub CLI as needed and keeps inboxes and drafts scoped to the GitHub account ID. The optional `GITHUB_TOKEN` override still supports fine-grained tokens. Give those tokens access to the target repositories, Pull requests write access to post reviews, and Checks and Commit statuses read access for CI.

The inbox dropdown filters the selected repositories. **Needs my review** shows open, ready-for-review PRs with an outstanding request for you or a team you belong to. **Failing CI** uses GitHub’s failing or errored check rollup. **Ready to merge** uses the same direct-merge rules as the merge dialog. A PR can appear in both CI and merge filters if GitHub allows a merge despite non-passing checks. The text search combines with any of the filters.

Each live filter loads its own data. **Ready to merge** skips per-PR checks in repositories where GitHub confirms you lack write access, the repository is archived, or all direct merge methods are disabled. When you open a filter or use **Refresh**, any saved results for the current PR revisions stay visible while the app checks GitHub. The status shows when those results were last checked and reports refresh failures. Demo filters use local sample data.

During a live session, repeat inbox refreshes reuse HTTPS connections when available and send GitHub's ETags for previously fetched PR list pages. A page that GitHub reports as unchanged reuses its saved rows. Refresh updates the inbox in place, keeping your selected PR and scroll position when those rows remain visible. The inbox draws rows as they come into view. Hover over a shortened title or select the PR to read its full title.

Select a pull request to see its overview, **Diff**, and **CI**. **Export review bundle** writes numbered JSON arrays into a new directory under the destination you choose. Each file is within the limit you set, including JSON framing. Read parts in filename order. Records carry the PR metadata, CI results when available, file metadata, and ordered patch lines. If a single record exceeds the limit, the export gives the required size and leaves no partial bundle. A file can lack a text patch, and GitHub caps the changed-file list at 3,000.

PR descriptions, review threads, and saved drafts display Markdown in the app. Headings, lists, task lists, tables, quotes, and code display locally. Web links open in your browser when clicked. Image descriptions display as text. Draft and reply editors accept Markdown source.

The **Diff** tab shows old and new line numbers, colors additions and deletions, and labels the language inferred from the filename or a recognized shebang. The diff text appears first. Large patches color the lines in view before styling the rest in the background. Recently viewed files reuse their syntax colors, and draft and thread markers update in place. Syntax colors use the available hunk text. **Settings** controls the app theme, diff font size, wrapping, line numbers, syntax colors, and default export limit. Preferences are stored under `${XDG_CONFIG_HOME:-$HOME/.config}/pr-mgr-ruby`. The demo has its own preferences.

Use **Settings → Time format** to choose local 24-hour time (the default), local 12-hour time, relative time, or UTC ISO 8601 for inbox updates and dated review comments.

Click a code line in **Diff** to open its comment editor, or move the diff cursor to the line and press **Enter**. A blue marker identifies lines with saved comments. **Review drafts** shows your pending comments across files. In demo mode, choose a review type and submit the batch to see the saved review and its inline comments. In live mode, review threads appear on their diff lines. The review dialog lists all loaded threads, including file-level and outdated comments. Sign in with an account that can review the target repository, then use **Review drafts → Submit to GitHub**. Comment and Request changes need a review summary. A confirmed submission clears the drafts it sent. If the outcome is uncertain, the app keeps the drafts and asks you to check the PR before retrying.

Open a marked line and choose **Open thread** to reply or change its status. The same controls are available for file-level or outdated threads from **Review drafts**. GitHub controls whether your GitHub account can resolve or reopen a live thread. The demo includes example threads and stores replies, resolutions, and reopenings locally.

Use **Merge…** on a selected PR to see the CI rollup, approval decision, and overall merge status. Choose one of the repository’s enabled merge methods and confirm with **Merge on GitHub**. The app rechecks the PR before sending the merge with the displayed head SHA. A branch that requires a merge queue can be opened in GitHub from the dialog. The optional fine-grained token needs **Contents: Read and write** for merging.

In the demo, sample PR **#42** is approved and ready to merge. **Merge locally** records the sample merge and removes it from the demo’s open inbox.

Drafts and demo review history live under `${XDG_DATA_HOME:-$HOME/.local/share}/pr-mgr-ruby`. Drafts are tied to both commit revisions and the old or new side of the selected line. Older drafts remain visible in the review dialog when a PR changes.

The **Diagnostics** tab flags trailing whitespace on added lines. It also parses new Ruby files when the complete file is present in the patch. Choose a CI check and click **Load CI annotations** to see repository lint and test findings that the check publishes, including file and line references. The app analyzes text and reads GitHub annotations without executing code from the pull request.

The SQLite cache lives under `${XDG_CACHE_HOME:-$HOME/.cache}/pr-mgr-ruby`. Repository selection is stored with the workspace data under `${XDG_DATA_HOME:-$HOME/.local/share}/pr-mgr-ruby`. Existing selections are imported from the cache on first use. Repository selection and cached data are scoped to the GitHub account, the optional launch token, public mode, or demo mode. Cached data and exports can contain private repository information.

Run the tests and static lint checks with:

```sh
bundle exec ruby -Itest -e 'Dir["test/*_test.rb"].sort.each { |file| require_relative file }'
bundle exec rubocop --lint
```

## Development plan

1. **Inbox and review preview.** This slice supports a manually selected set of repositories, open and draft PRs, text filtering, cached snapshots, a read-only diff and CI view, and a local review bundle export. GitHub calls run in a bounded Ruby thread pool. `keyed_coalescer` shares overlapping HTTP reads. `byte_batcher` enforces the serialized JSON file size.
2. **Review workflow.** Build on commit-anchored drafts, GitHub submissions, replies, and thread resolution with review activity and account switching.
3. **Maintainer queues and merge.** Build on the review-needed, failing-CI, and ready-to-merge filters with saved views and GitHub merge queues.
4. **Distribution and additional sources.** Test the XBPS package on Void x86_64 and AArch64 under Wayland and X11, then consider Flatpak. Add account selection and a credential store before adding other forges. Keep the implementation in Ruby unless profiling identifies a concrete need for a separate component.

Browser sign-in uses the official GitHub CLI OAuth client. Repository entry takes explicit repository names, including repositories in multiple organizations. An organization browser and multiple accounts are later product decisions.

## References

[Void Handbook on language packages](https://docs.voidlinux.org/config/external-applications.html) · [GitHub pull requests](https://docs.github.com/en/rest/pulls/pulls) · [GitHub check runs](https://docs.github.com/en/rest/checks/runs) · [GitHub commit statuses](https://docs.github.com/en/rest/commits/statuses)

[GitHub Primer syntax colors](https://primer.style/product/getting-started/react/theme-reference/)

[GitHub review comments API](https://docs.github.com/en/rest/pulls/comments) · [GitHub create review API](https://docs.github.com/en/rest/pulls/reviews#create-a-review-for-a-pull-request)

[GitHub reply API](https://docs.github.com/en/rest/pulls/comments#create-a-reply-for-a-review-comment) · [GitHub review thread mutations](https://docs.github.com/en/graphql/reference/pulls#resolvereviewthread)

[GitHub CLI sign-in](https://cli.github.com/manual/gh_auth_login) · [Credential refresh](https://cli.github.com/manual/gh_auth_token)

[GitHub merge API](https://docs.github.com/en/rest/pulls/pulls#merge-a-pull-request) · [Repository discovery API](https://docs.github.com/en/rest/repos/repos#list-repositories-for-the-authenticated-user)

## License

Copyright © 2026 Belligerently. Diff Inbox is licensed under the [GNU General Public License, version 3 only](LICENSE) (`GPL-3.0-only`).

The bundled [Primer Octicons](https://primer.style/octicons/) retain their [MIT license](assets/octicons/LICENSE). Their source revision is recorded in [assets/octicons/SOURCE](assets/octicons/SOURCE).
