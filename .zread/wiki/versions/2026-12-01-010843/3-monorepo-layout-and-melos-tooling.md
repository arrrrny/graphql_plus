This page explains how the `graphql_plus` repository is organized as a **monorepo** — a single repository that holds multiple related Dart and Flutter packages — and how the [Melos](https://melos.invertase.dev) task runner plus a `Makefile` work together to build, analyze, and test every package with a single command. By the end you will understand where each package lives, what commands are available, and how the pieces connect, so you can confidently navigate the codebase before diving into the [Quick Start](2-quick-start-installing-packages-and-running-your-first-query) or the [Star Wars example](4-running-the-star-wars-example-app).

## Why a Monorepo?

A monorepo keeps tightly-coupled packages side by side so they can be developed, versioned, and released together. This project ships **two published packages** that form a layered stack: a pure-Dart GraphQL client and a Flutter widget layer that sits on top of it. Keeping them in one repository means a change to the core client and the Flutter widgets that depend on it can be made and validated in a single pull request, with the tooling ensuring both packages still pass their checks.

```mermaid
graph TD
    subgraph Monorepo["graphql_plus monorepo"]
        Core["graphql_plus (pure Dart client)"]
        Flutter["graphql_flutter (Flutter widgets + hooks)"]
        Example["examples/starwars (demo app)"]
    end
    Flutter -->|depends on| Core
    Example -->|path dependency| Flutter
```

The Melos configuration declares the entire `packages/` tree as workspace members through a glob, so any new package added under `packages/` is automatically included without editing configuration. Sources: [melos.yaml](melos.yaml#L6-L7)

## Repository Layout

The top level of the repository separates **configuration**, **packages**, **examples**, and **tooling**. The two publishable packages live under `packages/`, the runnable demo lives under `examples/`, and everything else (CI workflows, the `Makefile`, Melos config, and Nix flakes) exists to support building and shipping those packages.

```
graphql_plus/
├── melos.yaml              # Melos workspace + task definitions
├── Makefile               # Human-friendly command shortcuts
├── flake.nix              # Nix dev shell (root)
├── .github/workflows/     # CI: build, test, and release automation
├── packages/
│   ├── graphql_plus/       # Pure Dart GraphQL client  (v5.2.5)
│   └── graphql_flutter/    # Flutter integration layer (v5.3.0)
├── examples/
│   └── starwars/          # Runnable Flutter demo app
└── example/               # Minimal single-file example + upload server submodule
```

Each package is a self-contained Dart/Flutter package with its own `pubspec.yaml`, `lib/`, and `test/` directory. The table below summarizes the two packages and their responsibilities.

| Package | Path | Version | Type | Responsibility |
|---|---|---|---|---|
| `graphql_plus` | `packages/graphql_plus` | 5.2.5 | Pure Dart | Core client: cache, links, `QueryManager`, exceptions |
| `graphql_flutter` | `packages/graphql_flutter` | 5.3.0 | Flutter | Widgets, hooks, `CacheProvider`, Hive init |

Sources: [packages/graphql_plus/pubspec.yaml](packages/graphql_plus/pubspec.yaml#L1-L3), [packages/graphql_flutter/pubspec.yaml](packages/graphql_flutter/pubspec.yaml#L1-L3)

Inside the core package, the `lib/src` directory is organized by concern — `cache`, `core`, `exceptions`, `links`, `scheduler`, and `utilities` — which mirrors the major subsystems you will explore in the Deep Dive sections. Sources: [packages/graphql_plus/ARCHITECTURE.md](packages/graphql_plus/ARCHITECTURE.md#L10-L27), [graphql_plus.dart](packages/graphql_plus/lib/graphql_plus.dart#L1-L14)

## Melos: The Monorepo Task Runner

Melos is the tool that lets you run a task across many packages at once. Its behavior is defined entirely in `melos.yaml`, which has three important parts: the package glob, the `scripts` (the named tasks), and the `command` section (bootstrap settings).

The `scripts` block is the heart of the configuration. Each script runs a shell command, but crucially it uses **`select-package`** filters so a task only runs against packages that match certain criteria — for example, only Flutter packages, or only packages that contain a `test/` directory.

| Script | Runs against | Command purpose |
|---|---|---|
| `flutter_analyze` | Flutter packages | `dart format` check + `flutter analyze --fatal-infos` |
| `client_analyze` | Non-Flutter packages | `dart format` check + `dart analyze --fatal-infos` |
| `flutter_test` | Flutter packages with `test/` | `flutter test` |
| `client_test` | Non-Flutter packages with `test/` | `dart pub get` + `dart pub run test` |
| `flutter_test_coverage` | Flutter packages with `test/` | `flutter test --coverage` |
| `client_test_coverage` | Non-Flutter packages with `test/` | `dart run test` + LCOV coverage formatting |
| `format` | All (no select) | `dart format -o write .` |

Sources: [melos.yaml](melos.yaml#L9-L62)

Two mechanisms make these scripts smart. First, **`select-package`** with `flutter: true` or `flutter: false` routes a task to the correct package type, while `dir-exists: test/` skips packages that have no tests. Second, the Flutter tasks declare `--depends-on="graphql"`, which tells Melos to run the dependency first — the Flutter tests and analysis depend on the core client being ready. Sources: [melos.yaml](melos.yaml#L10-L30)

Finally, the `command.bootstrap` section sets `usePubspecOverrides: true`, which lets Melos wire up local package overrides during `melos bootstrap` so the workspace resolves internally without publishing. Sources: [melos.yaml](melos.yaml#L64-L66)

## The Makefile: Friendly Command Shortcuts

While Melos defines *what* to run, the `Makefile` defines memorable *shortcuts* that the CI and contributors actually type. The first line aliases a long command to a short variable, so `$(CC)` expands to `dart pub global run melos`. The `dep` target is the entry point that installs the pinned Melos version, activates the changelog tool, and bootstraps the workspace. Sources: [Makefile](Makefile#L1-L10)

```mermaid
flowchart LR
    A["make dep"] --> B["activate melos 2.9.0"]
    B --> C["activate changelog_cmd"]
    C --> D["melos bootstrap"]
    D --> E["make check"]
    E --> F["ci_check_client"]
    E --> G["ci_check_flutter"]
```

The most useful targets for a beginner are grouped below. Note that the `ci_*` targets invoke Melos scripts with `--no-select`, meaning "run this script across every matching package rather than prompting for one."

| Target | What it does |
|---|---|
| `make dep` | Installs Melos 2.9.0 + changelog tool, then bootstraps |
| `make check` | Runs both client and Flutter checks (format + test) |
| `make analyze` | Formats, then runs client and Flutter analysis |
| `make fmt` | Runs the Melos `format` script across the repo |
| `make ci_check_client` | Runs the `client_test` Melos script |
| `make ci_check_flutter` | Runs the `flutter_test` Melos script |
| `make clean` | Runs `melos clean` to remove generated artifacts |

Sources: [Makefile](Makefile#L12-L58)

## How the Packages Connect

The two packages form a strict one-directional dependency: `graphql_flutter` builds on the core client and re-exports it, so Flutter users import a single library and get both the client and the widgets. The `graphql_flutter.dart` barrel file literally re-exports `package:graphql/client.dart` alongside its own widget and hook exports. Sources: [graphql_flutter.dart](packages/graphql_flutter/lib/graphql_flutter.dart#L1-L19), [packages/graphql_flutter/pubspec.yaml](packages/graphql_flutter/pubspec.yaml#L10-L21)

> **A note on naming you will notice:** the Melos scripts, the `Makefile`, and the release workflows still reference the upstream name `graphql` (for example `--depends-on="graphql"` and `relativePath: './packages/graphql/'`), while the on-disk package directory is `packages/graphql_plus`. This reflects that `graphql_plus` is a fork of `package:graphql` that is mid-transition. When reading the tooling, mentally map `graphql` → `graphql_plus`. Sources: [packages/graphql_plus/pubspec.yaml](packages/graphql_plus/pubspec.yaml#L1-L2), [melos.yaml](melos.yaml#L24), [Makefile](Makefile#L48)

The runnable demos sit outside the published packages. The Star Wars example consumes the Flutter package via a **local path dependency**, which is exactly what Melos bootstrap enables during development. Separately, `example/server` is a **git submodule** pointing at an external upload-examples repo used for file-upload testing. Sources: [examples/starwars/pubspec.yaml](examples/starwars/pubspec.yaml#L9-L14), [.gitmodules](.gitmodules#L4-L6)

## Reproducible Dev Environments with Nix

Two `flake.nix` files provide reproducible development shells. The root flake pins Flutter 3.13.x with an Android SDK and JDK 17, while the `packages/flake.nix` composes a more specific Android SDK (build tools 33.0.2, platform 33) with JDK 11. These are optional but guarantee every contributor uses the same toolchain. Sources: [flake.nix](flake.nix#L1-L29), [packages/flake.nix](packages/flake.nix#L17-L34)

## How CI Uses This Tooling

The GitHub Actions workflows are thin wrappers around the `Makefile`, which is why the tooling is consistent locally and in CI. The **Build** workflow checks formatting, the **Test** workflow runs `make dep` followed by both test suites, and the **release** workflows publish each package to Pub.dev when a matching tag is pushed. Sources: [.github/workflows/build.yml](.github/workflows/build.yml#L17-L26), [.github/workflows/test.yml](.github/workflows/test.yml#L17-L21)

| Workflow | Trigger | Key steps |
|---|---|---|
| `build.yml` | push / PR to `main` | `make dep`, format checks |
| `test.yml` | push / PR to `main` | `make dep`, client + Flutter tests |
| `release_dart.yml` | tag `graphql-v*` | publish core package |
| `release_flutter.yml` | tag `graphql_flutter-v*` | publish Flutter package |

Sources: [.github/workflows/release_dart.yml](.github/workflows/release_dart.yml#L4-L31), [.github/workflows/release_flutter.yml](.github/workflows/release_flutter.yml#L4-L31)

## Quick Command Reference

The following is the minimal mental model for daily work in this repo:

1. **First-time setup:** run `make dep` once to install Melos and bootstrap the workspace.
2. **Verify everything:** run `make check` to format-check, analyze, and test both packages.
3. **Work on one package:** change files under `packages/graphql_plus` or `packages/graphql_flutter`; Melos scripts automatically target the right package type.
4. **Run the demo:** follow the [Running the Star Wars Example App](4-running-the-star-wars-example-app) page.

## Where to Go Next

Now that you understand the layout and tooling, continue with the [Quick Start: Installing Packages and Running Your First Query](2-quick-start-installing-packages-and-running-your-first-query) to use the published packages, or jump to [Running the Star Wars Example App](4-running-the-star-wars-example-app) to see the monorepo in action. For the internal design of the core package, proceed to [Client Architecture and Apollo Client Lineage](7-client-architecture-and-apollo-client-lineage), and for the contribution workflow and CI details, see [Contributing Guide and CI Build Workflow](26-contributing-guide-and-ci-build-workflow).