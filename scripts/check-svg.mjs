import { readFileSync } from 'node:fs'

for (const file of ['icon.svg', 'docs/preview.svg']) {
  const text = readFileSync(file, 'utf8')
  const forbidden = ['<text', '<style', '<script', '<image', 'foreignObject', '@keyframes', 'animate']
    .filter(token => text.includes(token))
  const opacities = [...text.matchAll(/opacity="([^"]+)"/g)].map(m => m[1])
  const opens = [...text.matchAll(/<([a-zA-Z][\w:-]*)(\s[^>]*)?>/g)]
    .filter(m => !m[0].endsWith('/>')).map(m => m[1])
  const closes = [...text.matchAll(/<\/([a-zA-Z][\w:-]*)>/g)].map(m => m[1])
  const balanced = opens.length === closes.length
    && opens.every((name, i) => closes[closes.length - 1 - i] === name)
  const dims = text.match(/width="(\d+)" height="(\d+)" viewBox="([^"]+)"/)
  console.log(`  ${file}`)
  console.log(`    balanced=${balanced} forbidden=${forbidden.length ? forbidden.join(',') : 'none'}`)
  console.log(`    opacities=${opacities.length ? opacities.join(',') : 'none'}`)
  console.log(`    dims=${dims ? dims.slice(1).join(' | ') : 'MISSING'}`)
}
