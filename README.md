# Mage

Mage is a prompt-first coding agent written in [Magic](https://github.com/magic-language/magic). It can work in a checkout you supervise or run multiple workers in isolated Git worktrees. It supports explicit project verification, provider and tool limits, and JSONL traces.

## Build and test

Use Linux with the Magic 0.11 compiler on your PATH, Clang, Z3, Git, Bash, and GNU coreutils and findutils. The tests also use Python 3, Perl, and local mock provider servers.

```sh
magic check --no-cache src/main.mg
magic build --release --no-cache src/main.mg -o mage
export MAGIC_BIN="$(command -v magic)"
for suite in tests/*_test.mg; do
    magic test "$suite" --timeout-ms 180000 || exit 1
done
```

`MAGIC_BIN` gives Mage and its test subprocesses the compiler path for inline checks.

## Run Mage

Set the API credential for your configured route. The default route uses `OPENAI_API_KEY`. Start with a repository you trust and supply its usual verification command.

```sh
./mage "Add a regression test for invalid input" \
    --dir /path/to/repo --mode direct --verify "make test" \
    --budget-usd 0.50 --trace /tmp/mage-run.jsonl

./mage trace analyze /tmp/mage-run.jsonl
```

- `direct` works in the selected checkout. Review its changes with Git.
- `plan` asks for a plan. `swarm` can delegate work to isolated workers. Use `--workers` to bound parallelism.
- `team --recipe <path>` runs tasks declared in a JSON recipe. `repair --oracle-cmd <command>` evaluates changes against a scoring command.
- `./mage` starts the interactive session. `./mage --help` lists commands and flags.

Workers can run shell commands with your OS privileges. Git worktrees isolate Git changes, so use an OS-level sandbox when a checkout or its commands are untrusted. If Mage retains a worker after an interruption, inspect the worktree and run the relevant checks before resubmitting.

## Architecture

- [CLI and worker orchestration](src/main.mg) dispatches provider turns and tools, records worker outcomes, and routes submissions.
- [Provider adapters](src/adapters.mg) and [the coordinator](src/coordinator.mg) handle model protocols, budgets, and concurrency limits.
- [Refinery](src/refinery.mg) verifies candidates in integration worktrees and publishes eligible fast-forwards.
- [Worker journal](src/wal.mg) and [trace](src/trace.mg) record progress and decisions for recovery and inspection.

## License

Licensed under either the [MIT License](LICENSE-MIT) or the [Apache License, Version 2.0](LICENSE-APACHE), at your option.
