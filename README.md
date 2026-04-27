# nx glob-outputs perf bug — reproducer

When a cached nx target has `outputs` entries containing a glob (`*`, `**`)
or that resolve to a directory, nx's native `expand_outputs` (called inside
`NxCache.put` after every cached task) does a workspace-wide file walk that
scales with workspace size — even when the glob matches 0 or 1 files, and
regardless of how shallow the glob is anchored. Concrete file paths and pure
directory paths take <1 ms; any wildcard pays the walk.

Tested on **nx 22.7.0**, also reproduces on **22.1.3**.

> Sample output from `bash bench.sh` on the default 50,000-file seed
> (M-series Mac, APFS, warm OS file cache):
> ```
> concrete (1 entry):    mean=0.00 ms
> glob (1 entry, *):     mean=56.10 ms
> glob (1 entry, **):    mean=52.39 ms
> glob (5 entries, *):   mean=60.06 ms
> directory (1 entry):   mean=0.00 ms
> ```
> Concrete is thousands of times faster than the glob despite both targets
> writing the same single file.

## Reproduce

Requirements: `node` >= 18, `pnpm` >= 8, `bash`, `git`, `perl` (for the seed
generator — present on every Linux/macOS dev machine).

```sh
git clone <this repo>
cd nx-glob-outputs-repro
pnpm install
bash bench.sh
```

The first `bash bench.sh` invocation will generate `seed/` locally
(50,000 tiny `.ts` files spread across 1,000 leaf directories — see
[`scripts/generate-seed.sh`](scripts/generate-seed.sh)). Subsequent runs
reuse the existing seed.

### Amplifying the bug

The bug scales with workspace file count. To dial it up:

```sh
# 200k files — bigger walk, bigger glob mean.
SEED_FILES=200000 bash bench.sh

# 50k files at ~4 KB each — closer to a real codebase byte-size,
# stresses cold-cache disk-bound regimes.
SEED_FILE_SIZE_KB=4 bash bench.sh

# Combine.
SEED_FILES=200000 SEED_FILE_SIZE_KB=4 bash bench.sh
```

Re-running with a different `SEED_FILES` rebuilds `seed/` from scratch.
Same `SEED_FILES` is a no-op (idempotent).

> Absolute numbers depend heavily on disk speed, OS file cache state, and
> the seed size you pick. The **ratio** between the `concrete` and `glob`
> rows is what's diagnostic — it should be 3+ orders of magnitude on any
> reasonable workspace, with both rows running on the exact same nx
> machinery and writing the exact same single file.

## Expected

Two equivalent targets only differ in their `outputs` entry (see
[`packages/repro/package.json`](packages/repro/package.json)):

| target              | `outputs`                              |
| ------------------- | -------------------------------------- |
| `prebuild:concrete` | `["{projectRoot}/src/generated/file.ts"]` |
| `prebuild:glob`     | `["{projectRoot}/src/generated/*"]`       |

Both run the same trivial command (write one tiny file). Both have
`cache: true`. Both depend on the same single-file input.

`bench.sh` measures `expandOutputs(...)` cost directly via
[`probe.js`](probe.js), since wall-time around the full `nx` CLI is dominated
by ~1.3 s of nx startup that drowns out the bug. Direct measurement
isolates the hot path called by `NxCache.put`.

Indicative scaling (M-series Mac, warm cache, default `SEED_FILE_SIZE_KB=0`):

| seed files | concrete mean | glob mean | ratio |
| ---------- | ------------- | --------- | ----- |
| 20,000     | <0.01 ms      | ~20–30 ms | >2000× |
| 50,000     | <0.01 ms      | ~50–70 ms | >5000× |
| 200,000    | <0.01 ms      | ~200 ms+  | >20000× |

These are floor numbers from a fast SSD with everything in OS cache.
Typical Linux CI on slower disks or with cold caches sees per-file cost
~500× higher (we have observed glob means in the **multi-second range** on
a real ~15,000-file workspace).

## Why this matters

On real workspaces the cost compounds:

- The walk runs **once per cached task** as long as any output entry
  contains a glob. A target with five glob outputs still pays one walk per
  call, but every cached task with a glob output pays one full workspace
  walk.
- Workspaces with many small cached targets (codegen, build, copy, prebuild
  steps) call `NxCache.put` once per target. A monorepo running 200 cached
  tasks with one glob output each pays 200 walks.
- We have observed **~6.3 s per glob entry** on a 15,000-file workspace
  running on Linux CI hardware — turning what should be <1 ms of cache
  bookkeeping into the dominant cost of cached-task execution.

A concrete path or pure directory path hits a fast non-walk codepath. The
fix surface is therefore narrow: detect entries that don't contain `*`/`?`/
`[`/`{` and resolve them via `stat` instead of feeding them through the
walker.

## Related

- Call site: `packages/nx/src/tasks-runner/cache.ts` — `NxCache.put(...)`
  invokes `_expandOutputs(...)` after every cached task. In the installed
  build (`nx@22.7.0`):
  ```js
  // node_modules/nx/dist/src/tasks-runner/cache.js:378,424-427
  const expandedOutputs = await this.expandOutputsInWorkspace(outputs);
  ...
  async _expandOutputs(outputs, cwd) {
    const { expandOutputs } = require('../native');
    performance.mark('expandOutputs:start');
    const results = expandOutputs(cwd, outputs);
    ...
  }
  ```
- Native binding: `packages/nx/src/native/index.d.ts`
  ```ts
  export declare function expandOutputs(directory: string, entries: Array<string>): Array<string>
  ```
- Underlying Rust impl: `packages/nx/src/native/tasks/utils.rs`
  (`expand_outputs`), which falls through to a workspace-rooted walk
  whenever any entry contains a glob magic char.

## Layout

```
.
├── bench.sh                        # benchmark driver
├── probe.js                        # direct expandOutputs() microbenchmark
├── packages/repro/                 # the project with two cached targets
│   ├── package.json                # nx target definitions
│   └── src/index.ts                # the cache input (bench.sh dirties this)
├── scripts/generate-seed.sh        # synthetic source-tree generator
├── seed/                           # generated locally; gitignored
├── nx.json
├── package.json
└── pnpm-workspace.yaml
```

## What this reproducer is NOT

- Not a fix attempt.
- Not dependent on any nx plugin (`nx.json` has `useInferencePlugins: false`).
- Not dependent on a daemon (`bench.sh` runs with `NX_DAEMON=false`).
- Not dependent on Nx Cloud.
