# Factory replay benchmark

Replays a frozen set of closed issues to compare prompts, skills and models.

- `manifest.yaml` lists each issue with the commit it started from
  (`base_sha`), the commit that solved it (`solution_sha`), its tier and area,
  and the hidden tests that encode the expected behavior.
- `replay.sh` clones the repository at each `base_sha` into a scratch
  directory, copies the hidden tests from `solution_sha`, runs the agent
  command, and appends one row per issue to `results.tsv`:
  hidden-test pass rate, `check.sh` pass, diff lines, architecture violations,
  tokens and wall time. Use `--stub-gh` to record every GitHub write call
  instead of making it; a healthy replay has an empty `gh-writes.log`.
- `report.sh` prints the weekly delivery metrics: lead time, fix attempts per
  merged PR, escaped defects and merged PRs by model and tier.

Run a single issue:

```sh
dev-ops/factory/bench/replay.sh --issue 184 --agent-cmd '<agent command>' --check-cmd true
dev-ops/factory/bench/report.sh --days 7
```

The benchmark is intended for the factory host: it needs the model
credentials and a full checkout.
