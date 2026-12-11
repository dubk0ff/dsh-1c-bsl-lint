// Verify that the installer and its generated artifacts stay readable by
// Windows PowerShell 5.1.
//
// `installScript` is committed to the repository, so its encoding is a
// correctness property, not a style choice: 5.1 reads a BOM-less file as ANSI
// and Cyrillic inside string literals then breaks the parser. Editors and
// tooling routinely strip the BOM, so this check runs on demand and in review.
import { readFileSync } from 'node:fs'

const TEXT_FILES_WITH_CYRILLIC = [
  'assets/Install-BslLs.ps1',
  'assets/SKILL.md',
  'README.md',
  'CHANGELOG.md',
]

const BOM = [0xEF, 0xBB, 0xBF]

let failed = false

for (const file of TEXT_FILES_WITH_CYRILLIC) {
  const bytes = readFileSync(file)
  const hasBom = bytes[0] === BOM[0] && bytes[1] === BOM[1] && bytes[2] === BOM[2]
  // Only the .ps1 is executed by PowerShell, so only it must carry the BOM.
  const required = file.endsWith('.ps1')
  const ok = required ? hasBom : true
  if (!ok) failed = true
  const label = required ? (hasBom ? 'BOM ok' : 'BOM MISSING (required)') : (hasBom ? 'BOM ok' : 'no BOM (allowed)')
  console.log(`  ${file}: ${label}`)
}

if (failed) {
  console.error('\nPowerShell 5.1 cannot parse a BOM-less script that contains Cyrillic.')
  console.error('Rewrite the file as UTF-8 with BOM, for example:')
  console.error("  node -e \"const fs=require('fs');const p='assets/Install-BslLs.ps1';")
  console.error("fs.writeFileSync(p, '\\uFEFF' + fs.readFileSync(p,'utf8'))\"")
  process.exit(1)
}

console.log('\nEncoding check passed.')
