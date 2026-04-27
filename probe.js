const { expandOutputs } = require('nx/src/native')
const root = process.cwd()

function bench(label, entries, iters = 10) {
  expandOutputs(root, entries)
  const ts = []
  for (let i = 0; i < iters; i++) {
    const a = process.hrtime.bigint()
    expandOutputs(root, entries)
    const b = process.hrtime.bigint()
    ts.push(Number(b - a) / 1e6)
  }
  const mean = ts.reduce((a, b) => a + b, 0) / ts.length
  const min = Math.min(...ts)
  const max = Math.max(...ts)
  console.log(`${label}: mean=${mean.toFixed(2)}ms min=${min.toFixed(2)}ms max=${max.toFixed(2)}ms`)
}

bench('concrete (1 entry)', ['packages/repro/src/generated/file.ts'])
bench('glob (1 entry, *)', ['packages/repro/src/generated/*'])
bench('glob (1 entry, **)', ['packages/repro/src/generated/**'])
bench('glob (5 entries, *)', [
  'packages/repro/src/generated/*',
  'packages/repro/src/generated/*',
  'packages/repro/src/generated/*',
  'packages/repro/src/generated/*',
  'packages/repro/src/generated/*',
])
bench('directory (1 entry)', ['packages/repro/src/generated'])
