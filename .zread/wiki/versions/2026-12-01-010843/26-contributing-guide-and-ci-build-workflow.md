Welcome to the contribution hub for **graphql_plus**. This page is your practical map for moving from "I found a bug" to "my change is merged and published." It explains how to ask for help, file issues, submit a signed pull request, write commits the tooling understands, run the same checks locally that CI runs, and understand how a tagged release reaches Pub.dev. Everything here is beginner-friendly: you do not need to be a maintainer to follow along, and every command is one you can run on your own machine.

Sources: [CONTRIBUTING.md](CONTRIBUTING.md#L1-L11), [docs/dev/MAINTAINERS.md](docs/dev/MAINTAINERS.md#L10-L17)

## Where to Ask Questions First

Before you open an issue, know that **general support questions belong on Stack Overflow, not in the issue tracker**. The project deliberately keeps GitHub issues reserved for concrete bug reports and feature requests, and maintainers will systematically close support-style issues and redirect them. Tag your Stack Overflow question with both `flutter` and `graphql` so the right people see it, and remember that public Q&A stays searchable and helps future readers. If you prefer real-time conversation, the project maintains a Discord channel for quick back-and-forth.

Sources: [CONTRIBUTING.md](CONTRIBUTING.md#L13-L25)

## Filing an Issue That Gets Action

A useful issue is a **reproducible** issue. The maintainers ask for a minimal reproduction because it lets them confirm the bug quickly, avoid chasing the wrong problem, and often helps you discover the real cause yourself while shrinking the example. Issues without enough information to reproduce will be closed, so invest in the reproduction up front. The repository ships two structured templates that guide you: a **Bug report** template (labeled `bug`) that asks for reproduction steps, expected behavior, device/execution context, and an optional stacktrace, and a **Feature request** template (labeled `enhancement`) that asks you to describe the problem, the solution you want, and alternatives you considered. For a **major feature**, open an issue and outline the proposal first so the team can coordinate and avoid duplicated effort; **small features** can go straight to a pull request.

Sources: [CONTRIBUTING.md](CONTRIBUTING.md#L27-L43), [.github/ISSUE_TEMPLATE/bug_report.md](.github/ISSUE_TEMPLATE/bug_report.md#L1-L31), [.github/ISSUE_TEMPLATE/feature_request.md](.github/ISSUE_TEMPLATE/feature_request.md#L1-L21)

A small bot configuration also nudges for completeness: when an issue or PR body is left at the bare template (or given a low-effort title like "updates"), the `request-info` bot adds a `needs more info` label and posts a friendly reminder. Treat that label as a signal to flesh out your description, not as a rejection.

Sources: [.github/config.yml](.github/config.yml#L1-L31)

## Submitting a Pull Request, Step by Step

The pull request path is deliberately linear so that nothing gets lost between your fork and the merged result. The diagram below traces the happy path from forking the repository to updating your local `master` after the merge.

```mermaid
flowchart TD
    A[Search existing PRs] --> B[Fork zino-app/graphql-flutter]
    B --> C{Change type?}
    C -->|Bug fix| D[Branch from master]
    C -->|New feature| E[Branch from beta]
    D --> F[Write patch + tests]
    E --> F
    F --> G[Update docs]
    G --> H[Signed commit: git commit -S -a]
    H --> I[Push branch to origin]
    I --> J[Open PR to master or beta]
    J --> K{Changes requested?}
    K -->|Yes| L[Rebase + force push]
    L --> J
    K -->|No| M[Merged]
    M --> N[Delete branch + pull upstream]
```

Before you start, search open and closed PRs to avoid duplicating work, and make sure an issue already describes the problem or design. Create your branch off `master` for bug fixes and off `beta` for new features, then commit with the `-S` flag so your commits are **signed** — signing is a hard requirement, and unsigned commits will block the merge. When a maintainer requests changes, rebase interactively (`git rebase master -i`) and force-push (`git push -f`) to update the PR in place. After the merge, delete the remote and local branches and fast-forward your `master` from upstream.

Sources: [CONTRIBUTING.md](CONTRIBUTING.md#L61-L144)

The PR template reinforces the same contract and adds one subtle but important rule: **put the same description inside the commit body**, not only in the GitHub PR field. This protects the history if the project ever changes hosting providers, so the context lives in git itself rather than in an external, potentially unstable source.

Sources: [.github/PULL_REQUEST_TEMPLATE.md](.github/PULL_REQUEST_TEMPLATE.md#L1-L9)

## Commit Messages That Drive Releases

Commit messages are not cosmetic here — **the changelog and release notes are generated directly from them**, so a malformed message can break the release pipeline. Every commit follows a structured format with a mandatory header and optional body and footer, and no line may exceed 100 characters.

```
<type>(<scope>): <subject>
<BLANK LINE>
<body>
<BLANK LINE>
<footer>
```

The header combines a **type**, an optional **scope**, and a **subject**. The table below summarizes the allowed values, all drawn from the maintainers' guide.

| Component | Allowed Values | Meaning |
|-----------|----------------|---------|
| Type | `feat` | A new feature |
| Type | `fix` | A bug fix |
| Type | `deprecate` | Deprecate a feature and begin removal (3 official releases or 1 major release) |
| Type | `remove` | End-of-life for a feature |
| Scope | `graphql` | Changes to the graphql client |
| Scope | `graphql_flutter` | Changes to the graphql_flutter package |
| Subject | imperative, present tense | "change" not "changed"; lowercase first letter; no trailing dot |

The **subject** must be a succinct, imperative, present-tense description with a lowercase first letter and no trailing period. The **body** is free-form, but if you are fixing an exception or wrong behavior you **must** include the details or stacktrace so search engines can index it. The **footer** should carry a closing reference to an issue when one exists.

Sources: [docs/dev/MAINTAINERS.md](docs/dev/MAINTAINERS.md#L49-L130)

## Coding Rules

The project follows a small, opinionated set of rules that favor clarity over cleverness. All features and bug fixes **must be covered by one or more unit tests**, all public API methods **must be documented**, and the codebase follows the [Effective Dart Style Guidelines](https://dart.dev/guides/language/effective-dart/style). Beyond the hard rules, the guide encourages a pragmatic mindset: do the simplest thing when the right approach is unclear, mark uncertain optimizations or ugly corner cases with a `/* FIXME: */` comment, avoid overdesign ("unused code is buggy code"), and keep each patch small and reviewable so you do not end up "shaving infinite yaks."

Sources: [docs/dev/MAINTAINERS.md](docs/dev/MAINTAINERS.md#L19-L46), [CONTRIBUTING.md](CONTRIBUTING.md#L146-L148)

## Local Development with Melos and Make

This is a **Melos monorepo**. The `melos.yaml` file globs every package under `packages/**` and defines the analyze, test, and coverage scripts that both humans and CI rely on. The `Makefile` is the friendly front door: it wraps Melos commands into short targets so you do not have to memorize flags. The most important targets are summarized below.

| Make Target | What It Runs | When to Use |
|-------------|--------------|-------------|
| `make dep` | Activates melos 2.9.0 + changelog_cmd, then `melos bootstrap` | First-time setup, and what CI runs first |
| `make analyze` | Formats, then runs client + flutter analyzers | Before pushing, to catch lint/format issues |
| `make check` | Runs client + flutter test suites | Full local test pass |
| `make ci_check_client` | Runs the Dart (client) tests | Mirrors the CI test job for the client |
| `make ci_check_flutter` | Runs the Flutter tests | Mirrors the CI test job for Flutter |
| `make ci_coverage_client` | Runs client tests with coverage | Produces the client lcov report |
| `make ci_coverage_flutter` | Runs Flutter tests with coverage | Produces the Flutter lcov report |
| `make changelog` | Regenerates changelogs for both packages | Release preparation |

The Melos scripts themselves reveal an important split: packages are partitioned by whether they depend on Flutter. The `client_*` scripts target non-Flutter packages (`flutter: false`) and run `dart pub run test`, while the `flutter_*` scripts target Flutter packages (`flutter: true`) and run `flutter test`. Both analyze variants run `dart format --set-exit-if-changed .` first, which is why a formatting slip fails CI before any test even runs.

Sources: [melos.yaml](melos.yaml#L1-L67), [Makefile](Makefile#L1-L59)

> **Heads-up for this fork:** the repository has been forked and the core client package is now `packages/graphql_plus` (see its `pubspec.yaml`), but several `Makefile` and workflow targets still point at the legacy `packages/graphql` path — for example `changelog_client` and the release workflows' `relativePath: './packages/graphql/'`. If you run `make changelog` or a release job as-is, update those stale paths to `packages/graphql_plus` first. Melos itself is unaffected because it discovers packages via the `packages/**` glob.

Sources: [Makefile](Makefile#L47-L53), [.github/workflows/release_dart.yml](.github/workflows/release_dart.yml#L23-L31), [packages/graphql_plus/pubspec.yaml](packages/graphql_plus/pubspec.yaml#L1-L4)

## The CI Build Workflow

Continuous integration is split into three focused GitHub Actions workflows that all trigger on pushes and pull requests to `main`. Keeping them separate means a formatting failure, a test failure, and a coverage drop each surface as distinct, easy-to-read signals. The diagram below shows how a single push flows through all three.

```mermaid
flowchart LR
    Push[Push / PR to main] --> Setup[Checkout + flutter-action stable]
    Setup --> Dep[make dep]
    Dep --> Build[Build workflow]
    Dep --> Test[Test workflow]
    Dep --> Cov[Codecoverage workflow]
    Build --> B1[ci_fmt_client]
    Build --> B2[ci_fmt_flutter]
    Test --> T1[ci_check_client]
    Test --> T2[ci_check_flutter]
    Cov --> C1[ci_coverage_client + upload]
    Cov --> C2[ci_coverage_flutter + upload]
```

The **Build** workflow is the gatekeeper for style: after installing dependencies it runs `make ci_fmt_client` and `make ci_fmt_flutter`, both of which execute the analyzer (and therefore the format check). Because the analyze scripts call `dart format --set-exit-if-changed`, any unformatted file fails the build immediately. The **Test** workflow installs dependencies and then runs `make ci_check_client` followed by `make ci_check_flutter`, executing the full Dart and Flutter test suites on the stable channel. All three workflows pin `subosito/flutter-action@v2` on the `stable` channel and run on `ubuntu-latest`, so the environment is identical whether you run locally or in the cloud.

Sources: [.github/workflows/build.yml](.github/workflows/build.yml#L1-L27), [.github/workflows/test.yml](.github/workflows/test.yml#L1-L22)

## Code Coverage and Codecov

The **Codecoverage** workflow runs both coverage targets and uploads each report to Codecov under a distinct flag — `graphql` for the client and `graphql_flutter` for the Flutter package — so the two packages are tracked independently. The `.codecov.yml` configuration keeps the gate gentle for newcomers: a PR only fails if project coverage drops by more than **1%**, patch-level coverage is turned off, and generated files (`*.g.dart`) and examples are excluded from the score. This means you are not punished for small, honest dips, but a large untested change will be flagged.

Sources: [.github/workflows/codcoverage.yml](.github/workflows/codcoverage.yml#L1-L33), [.codecov.yml](.codecov.yml#L1-L15)

## How Releases Happen

Releases are tag-driven and automated, which is why commit message discipline matters so much. The maintainers bump the version in the package's `pubspec.yaml` and its `changelog.json`, regenerate the changelog with `make changelog_*` (after exporting a `GITHUB_TOKEN`), and then create a GitHub release whose **tag name decides what gets published**. The table below maps each tag pattern to the workflow it triggers.

| Release Tag Pattern | Workflow | Publishes |
|---------------------|----------|-----------|
| `graphql-v*` | Release (dart) | The `graphql` (client) package |
| `graphql_flutter-v*` | Release (flutter) | The `graphql_flutter` package |
| `v-packages-*` | Release (packages) | Both packages, client first then Flutter |
| `v{version}` (no prefix) | All packages | Everything, useful for a coordinated major release |

Each publishing job uses `k-paxian/dart-package-publisher` with a `CREDENTIAL_JSON` secret, sets `skipTests: true` (because the Test workflow already validated the code), and uses `dryRunOnly` so that non-release events only perform a dry run. The single-package workflows (`release_dart`, `release_flutter`) additionally declare a `workflow_run` dependency on the **Build** and **Test** workflows completing on `main`, tying publication to a green build. Note again the stale-path caveat: these workflows point at `./packages/graphql/`, which must be corrected to `./packages/graphql_plus/` in this fork before a real release.

Sources: [docs/dev/MAINTAINERS.md](docs/dev/MAINTAINERS.md#L132-L149), [.github/workflows/release_dart.yml](.github/workflows/release_dart.yml#L1-L31), [.github/workflows/release_flutter.yml](.github/workflows/release_flutter.yml#L1-L31), [.github/workflows/release_packages.yml](.github/workflows/release_packages.yml#L1-L42)

## Your First Contribution Checklist

If you are brand new, follow this ordered path and you will satisfy every automated gate on the first try. Run `make dep` once to bootstrap, make your change on a fresh branch with tests and docs, run `make analyze` and `make check` locally to preview CI, commit with a signed, convention-compliant message, push, and open the PR. The CI Build, Test, and Codecoverage workflows will then run automatically, and a maintainer will review once the checks are green.

Sources: [CONTRIBUTING.md](CONTRIBUTING.md#L61-L115), [Makefile](Makefile#L5-L29)

## Where to Go Next

To understand the tooling that powers the commands above, read [Monorepo Layout and Melos Tooling](3-monorepo-layout-and-melos-tooling). To see the testing patterns your patches must follow, continue to [Testing Strategy, Mock Servers, and Coverage](25-testing-strategy-mock-servers-and-coverage). And to understand the execution engine your tests exercise, explore [Client Architecture and Apollo Client Lineage](7-client-architecture-and-apollo-client-lineage).