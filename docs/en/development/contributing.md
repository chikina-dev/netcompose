# Contributing to netcompose

Use an Apple silicon Mac with macOS 26 or later. CI and distribution use Xcode 27.1. Run these commands at the repository root.

## Development environment

```sh
make build
export PATH="$PWD/.build/netcompose/debug:$PATH"
export NETCOMPOSE_HOME="$HOME/Library/Application Support/netcompose-dev"
netcompose -f Examples/two-node/compose.yml config
```

The build signs the CLI and both daemons and checks virtualization entitlements. Keep a separate development home. Use `netcompose system start` to start and `netcompose system stop` before rebuilding.

## Verification

```sh
make lint
make test
make tools
make check
```

- `make test` and `swift test` run without Java and omit VM and formal conformance checks. `make regressions` selects lifecycle regressions.
- `make tools` downloads TLA+ Tools 1.8.0 and verifies SHA-256. `make check` needs Java. CI uses Temurin 21. Set `JAVA` to a local executable to select a JVM.
- `make models` checks eight specifications with TLC. `make conformance` regenerates graphs and checks Swift. Even on a verified graph cache hit, `make check` reruns the Swift checks.
- `make check` generates the requirements independently from the current source and compares them with the test manifest and observations. It also checks signatures and examples. CI retains evidence temporarily.

```sh
export NETCOMPOSE_EVIDENCE="$(mktemp -d "$PWD/.build/verification.XXXXXXXX")"
make check
make check-evidence
unset NETCOMPOSE_EVIDENCE
```

Use matching inputs and tooling and a fresh directory per run. Review `coverage.summary` for missing, unreached, unchecked, unclassified, failed and unexpected cases. Later successes cannot hide a failure from the same run.

## Checking changes

Read Philosophy and Architecture. Specify observations for accepted, refused and resumed work. Review state, input, transition, effect, contract and recovery coverage. Obtain agreement for changes to expectations or scope and explain the rationale in review. Check the Git diff independently for simultaneous removal of tests and required behavior.

```sh
make extended
NETCOMPOSE_EXPLORE_SECONDS=60 NETCOMPOSE_SEED=100 swift test --filter exploreEventOrders
NETCOMPOSE_REPLAY=.build/evidence/100-original.json swift test --filter exploreEventOrders
```

Use `make extended` for longer exploration and mutation tests. Replace the replay path with the actual saved file. SQLite trigger interruptions are pre-commit failures. Child process termination covers interruptions across commits.

## VM tests

```sh
make integration
make integration SUITE=Registry
make integration SUITE=BuildKit
make integration SUITE=LaunchAgent
make integration SUITE=Internet
```

Core runs by default and includes forced shutdown of test daemons in an isolated home. You need internet access and free /24 subnets under 172.29 with third octets 231–233, 237–239, 242 and 246. Optionally point `NETCOMPOSE_TEST_OCI` to an Alpine 3.22 OCI directory or tar.

## Documentation

```sh
cd docs
npm ci
npm run dev
npm run check
npm run build
```

Use Node.js 24. Review Japanese text first, update English and check examples and options in both languages. The contributor guide also appears on the website.

## Release

1. Verify main CI and the bilingual site checks. Keep commands and storage compatible across patch releases.
2. Push an unused `vX.Y.Z` tag for the release commit. Explain changes, compatibility and upgrade precautions in the release notes.
3. Release reuses evidence only for the exact commit and environment. Every release runs `make package` and `make verify-archive` to verify extracted binaries, entitlements, examples and Core. Signing is ad hoc without notarization.
4. Verify GitHub Releases, SHA-256, the Homebrew tap and GitHub Pages. Run `brew test chikina-dev/tap/netcompose` and check startup.

Check the tag and failed step before retrying. Never overwrite published assets. Run the Homebrew workflow on main to retry a tap update alone. Keep the site aligned with the latest stable version and use manual deployment for documentation corrections.
