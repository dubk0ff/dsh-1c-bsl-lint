/**
 * Bundled `dsh-1c-bsl-lint` skill provider for DeepSeek Harness.
 *
 * Contributes one runtime skill that tells the agent how to run BSL Language
 * Server against 1C:Enterprise (BSL) sources. The skill body is assembled at
 * load time so the paths it prints are the paths this installation actually
 * resolved, rather than the paths of the machine the package was authored on.
 *
 * @module dsh-1c-bsl-lint
 */

import { access, readFile } from 'node:fs/promises'
import { homedir } from 'node:os'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'

const PROVIDER_NAME = '1c-bsl-lint'
const SKILL_NAME = 'dsh-1c-bsl-lint'
const PACKAGE_DIR = dirname(fileURLToPath(import.meta.url))
const TEMPLATE_URL = new URL('./assets/SKILL.md', import.meta.url)
const ASSETS_DIR = fileURLToPath(new URL('./assets/', import.meta.url))

const DEFAULT_TOOL_DIR_NAME = 'dsh-1c-bsl-lint'

const DESCRIPTION = 'Проверка кода 1С (BSL) линтером BSL Language Server: статический анализ модулей, разбор замечаний по номерам стандартов v8std, проверка синтаксиса, метрики сложности. Используй, когда написан или изменён код на встроенном языке 1С и его нужно проверить перед отдачей пользователю, когда пользователь просит «проверь модуль», «прогони линтер», «есть ли ошибки», «соответствует ли стандартам», либо когда разбирается конкретное замечание BSL LS (код диагностики вида UnusedLocalMethod, LineLength, MissingCodeTryCatchEx).'

const WHEN_TO_USE = 'Написан или изменён код 1С (BSL); нужно проверить модуль перед отдачей, разобрать замечание линтера, получить метрики сложности или убедиться в отсутствии синтаксических ошибок.'

const RESOURCE_BASE = { kind: 'directory', path: ASSETS_DIR }

/**
 * Skill precedence rank.
 *
 * The registry sorts candidates ascending, so a lower rank wins a duplicate
 * name. The filesystem provider's user root (`<dshHome>/skills`) uses 400, so
 * 350 keeps this bundle's copy winning over a hand-written file of the same
 * name, whose paths may point at a directory this plugin never installs into.
 */
const SKILL_RANK = 350

/**
 * Normalize the row configuration.
 *
 * A locally linked bundle resolves no Harness packages, so the row is validated
 * here instead of through a `Config` schema. A wrong type is reported once at
 * activation rather than failing the whole plugin.
 *
 * @param ctx - the calling context, used for diagnostics.
 * @param config - the raw `config` mapping from the Loader row.
 * @returns the resolved configuration.
 */
function resolveConfig(ctx, config) {
  const toolDir = config?.toolDir ?? null
  const javaCommand = config?.javaCommand ?? 'java'

  if (toolDir !== null && typeof toolDir !== 'string') {
    ctx.logger.warn(`${name}: toolDir must be a string or null; using the default tool directory`)
  }
  if (typeof javaCommand !== 'string' || javaCommand.length === 0) {
    ctx.logger.warn(`${name}: javaCommand must be a non-empty string; using "java"`)
  }

  return {
    toolDir: typeof toolDir === 'string' ? toolDir : null,
    javaCommand: typeof javaCommand === 'string' && javaCommand.length > 0 ? javaCommand : 'java',
  }
}

/** Cordis plugin name. */
export const name = 'skill-1c-bsl-lint'

/** The skill registry this provider contributes to. */
export const inject = ['skills']

/**
 * Expand a leading `~` and resolve the path.
 * @param value - configured or default path.
 * @returns the absolute path for this machine.
 */
function expandHome(value) {
  if (value === '~') return homedir()
  if (value.startsWith('~/') || value.startsWith('~\\')) {
    return join(homedir(), value.slice(2))
  }
  return resolve(value)
}

/**
 * Resolve the tool directory this installation should use.
 *
 * An explicit `toolDir` always wins. Otherwise prefer `$DSH_1C_BSL_LINT_HOME`,
 * then the per-user Harness tool root, so a machine that installed the linting
 * tools once keeps one copy across profiles.
 *
 * @param config - resolved plugin configuration.
 * @returns the absolute tool directory.
 */
function resolveToolDir(config) {
  if (typeof config.toolDir === 'string' && config.toolDir.length > 0) {
    return expandHome(config.toolDir)
  }
  const fromEnvironment = process.env.DSH_1C_BSL_LINT_HOME
  if (typeof fromEnvironment === 'string' && fromEnvironment.length > 0) {
    return expandHome(fromEnvironment)
  }
  return join(process.env.DSH_HOME ?? join(homedir(), '.dsh'), 'tools', DEFAULT_TOOL_DIR_NAME)
}

/**
 * Render an environment-variable lookup the skill body can quote back.
 *
 * An unset variable yields prose rather than an empty string: the template wraps
 * this value in backticks, and an empty replacement would leave a bare `` pair
 * that reads as a broken document.
 *
 * @param name - variable name.
 * @returns a sentence fragment naming the current value or its absence.
 */
function environmentHint(name) {
  const value = process.env[name]
  return typeof value === 'string' && value.length > 0
    ? `Сейчас она указывает на \`${value}\`.`
    : 'Сейчас она не задана, поэтому используется значение по умолчанию.'
}

/**
 * Substitute the placeholders a skill body may use.
 * @param template - the skill body template, with `{{TOKEN}}` placeholders.
 * @param values - replacement text per token.
 * @returns the skill body with every recognised token replaced.
 */
function renderTemplate(template, values) {
  let rendered = template
  for (const [token, value] of Object.entries(values)) {
    rendered = rendered.replaceAll(`{{${token}}}`, value)
  }
  return rendered
}

/**
 * Whether a path currently exists.
 * @param path - candidate path.
 * @returns whether the path is readable.
 */
async function exists(path) {
  try {
    await access(path)
    return true
  } catch {
    return false
  }
}

/**
 * Read the template generation the bundled installer produces.
 *
 * The expected value is read from the installer rather than repeated here, so a
 * future template change cannot leave this comparison silently stale.
 *
 * @returns the template version, or `null` when it cannot be read.
 */
async function readExpectedTemplateVersion() {
  try {
    const source = await readFile(join(PACKAGE_DIR, 'assets', 'Install-BslLs.ps1'), 'utf8')
    const match = source.match(/LauncherTemplateVersion\s*=\s*'([^']+)'/)
    return match ? match[1] : null
  } catch {
    return null
  }
}

/**
 * Read the template generation recorded inside an installed launcher.
 *
 * The marker was added in 1.4.0, so an older launcher reports `null`: that is
 * exactly the stale case this check exists to surface.
 *
 * @param launcherPath - absolute path to the installed launcher.
 * @returns the recorded version, or `null` when absent or unreadable.
 */
async function readLauncherTemplateVersion(launcherPath) {
  try {
    const source = await readFile(launcherPath, 'utf8')
    const match = source.match(/^# Template generation:\s*(\S+)\s*$/m)
    return match ? match[1] : null
  } catch {
    return null
  }
}

/**
 * Compose the warning shown when the installed launcher predates the package.
 *
 * A plugin upgrade does not rewrite the generated launcher: only rerunning the
 * installer does. The old copy keeps working, so the drift is invisible unless
 * something reports it — which is how a launcher without the context checks ran
 * unnoticed while the package already had them.
 *
 * @param launcher - absolute path to the installed launcher.
 * @param found - template version recorded in that launcher, or `null`.
 * @param expected - template version the package produces.
 * @returns markdown lines to prepend to the status block.
 */
function staleLauncherWarning(launcher, found, expected) {
  const detail = found === null
    ? 'она создана до 1.4.0 и не содержит маркера версии'
    : `она от шаблона ${found}, а пакет ставит ${expected}`

  // The quoted command mixes forward slashes for the package path with the
  // launcher's own directory; both are normalised so the copied command runs.
  const installScriptPath = join(PACKAGE_DIR, 'assets', 'Install-BslLs.ps1').replace(/\\/g, '/')
  const toolDir = dirname(launcher)

  return [
    '> **ВНИМАНИЕ: установленная обёртка устарела.**',
    `> \`${launcher}\` — ${detail}.`,
    '> Обновление плагина не перезаписывает обёртку: это делает только повторный запуск',
    '> установщика. Пока он не выполнен, обёртка не знает про текущие коды возврата',
    '> (`reason=`, код 3 при неполном анализе) и про проверку временного каталога, поэтому',
    '> результат её прогонов может быть неполным без предупреждения.',
    '>',
    '> Попроси пользователя выполнить:',
    '>',
    '> ```powershell',
    `> pwsh -NoProfile -File '${installScriptPath}' -ToolDir '${toolDir}' -Force`,
    '> ```',
    '>',
    '> Проверить расхождение без переустановки: тот же скрипт с ключом `-Check`.',
    '',
  ]
}

/**
 * Read the mode record the installer writes.
 *
 * The record is written without a BOM, but earlier versions wrote one and a
 * leading `\uFEFF` makes `JSON.parse` throw — the record would then look absent
 * and the skill would tell the agent to install tools that are already there.
 * The marker is stripped rather than trusted either way.
 *
 * @param toolDir - resolved tool directory.
 * @returns the recorded mode and runtime path, or `null` when not installed.
 */
async function readInstalledMode(toolDir) {
  try {
    const raw = await readFile(join(toolDir, 'mode.json'), 'utf8')
    const parsed = JSON.parse(raw.replace(/^\uFEFF/, ''))
    return {
      // The installer records the mode in the casing of its `-Mode` parameter.
      mode: typeof parsed.mode === 'string' ? parsed.mode.toLowerCase() : null,
      runtime: typeof parsed.runtime === 'string' ? parsed.runtime : null,
    }
  } catch {
    return null
  }
}

/**
 * Compose the skill body for this installation.
 *
 * The body always carries the setup path, because the analyzer is a binary
 * distribution that cannot be bundled into a Node package. When the tools are
 * already present the setup paragraph is delivered as a short confirmation of
 * the installed mode instead of an instruction.
 *
 * @param config - resolved plugin configuration.
 * @returns the markdown skill body.
 */
async function buildSkillBody(config) {
  const toolDir = resolveToolDir(config)
  const template = await readFile(TEMPLATE_URL, 'utf8')
  const installScript = join(PACKAGE_DIR, 'assets', 'Install-BslLs.ps1')
  const launcher = join(toolDir, 'Invoke-BslCheck.ps1')

  const launcherPresent = await exists(launcher)
  const installed = launcherPresent ? await readInstalledMode(toolDir) : null
  const ready = launcherPresent && installed?.mode !== null && installed !== null

  // The staleness check runs whenever a launcher is present, including the
  // half-installed case: a launcher without a readable mode record is itself a
  // reason to reinstall.
  let staleWarning = []
  if (launcherPresent) {
    const [found, expected] = await Promise.all([
      readLauncherTemplateVersion(launcher),
      readExpectedTemplateVersion(),
    ])
    if (expected !== null && found !== expected) {
      staleWarning = staleLauncherWarning(launcher, found, expected)
    }
  }

  let status
  if (!ready) {
    status = [
      '**Перед первым запуском инструменты нужно установить.** Готовой обёртки',
      `\`${launcher}\` пока нет.`,
      '',
      'Попроси пользователя выполнить одну команду (каталог инструментов:',
      `\`${toolDir}\`):`,
      '',
      '```powershell',
      `pwsh -NoProfile -File '${installScript}' -ToolDir '${toolDir}'`,
      '```',
      '',
      'Работает и в Windows PowerShell 5.1, и в PowerShell 7. Java **не требуется**:',
      'установщик сам выберет автономную сборку со встроенной средой выполнения',
      '(около 160 МБ). Если в PATH уже есть Java 21 или новее, он поставит меньшую',
      'сборку на 124 МБ. Ничего не запускай за пользователя: установка обращается к',
      'сети, а каталог инструментов лежит вне рабочей папки — под песочницей DSH может',
      'потребоваться доступ на запись в него.',
    ].join('\n')
  } else if (installed.mode === 'standalone') {
    status = [
      '**Инструменты на месте, режим `standalone` (встроенная среда выполнения).**',
      'Java не нужна, проверка запускается сразу.',
      '',
      `- обёртка: \`${launcher}\``,
      `- сборка: \`${installed.runtime}\``,
    ].join('\n')
  } else {
    status = [
      '**Инструменты на месте, режим `jar`.**',
      '',
      `- обёртка: \`${launcher}\``,
      `- JAR: \`${installed.runtime}\``,
      `- java: \`${config.javaCommand}\``,
    ].join('\n')
  }

  if (staleWarning.length > 0) {
    status = [...staleWarning, status].join('\n')
  }

  return renderTemplate(template, {
    TOOL_STATUS: status,
    TOOL_DIR: toolDir,
    LAUNCHER: launcher,
    JAVA_COMMAND: config.javaCommand,
    INSTALL_SCRIPT: installScript,
    DSH_1C_BSL_LINT_HOME: environmentHint('DSH_1C_BSL_LINT_HOME'),
    ASSETS_DIR,
  })
}

/** Skill summary that never changes for the life of the plugin. */
const CANDIDATE = {
  name: SKILL_NAME,
  description: DESCRIPTION,
  whenToUse: WHEN_TO_USE,
  invocation: { modelInvocable: true, userInvocable: true },
  provider: PROVIDER_NAME,
  source: 'bundled',
  resourceBase: RESOURCE_BASE,
  rank: SKILL_RANK,
  locator: SKILL_NAME,
}

/**
 * Warn when another provider also offers a `dsh-1c-bsl-lint` skill.
 *
 * A registered but unreachable skill is the worst outcome for this bundle: the
 * install looks successful while every agent keeps loading a different body,
 * possibly pointing at a tool directory this plugin never installs into. The
 * winner is decided by rank, which the registry does not expose as an event, so
 * this observes the merged catalog once providers have settled.
 *
 * @param ctx - the calling Cordis context.
 */
function watchForShadowing(ctx) {
  let reported = false

  const inspect = async () => {
    if (reported) return
    try {
      const skills = await ctx.skills.list({})
      const collisions = skills.filter(skill => skill.name === SKILL_NAME && skill.provider !== PROVIDER_NAME)
      if (collisions.length === 0) return
      reported = true
      for (const collision of collisions) {
        ctx.logger.warn(
          `${name}: another skill provider also offers "${SKILL_NAME}" `
          + `(provider "${collision.provider}", source "${collision.source}"${collision.path ? `, ${collision.path}` : ''}). `
          + `This bundle's copy has rank ${SKILL_RANK} and wins only if it outranks that provider.`,
        )
      }
    } catch {
      // The catalog is best-effort diagnostics; a failed read must not affect activation.
    }
  }

  void inspect()
}

/**
 * Register the `dsh-1c-bsl-lint` skill on `ctx.skills`.
 * @param ctx - the calling Cordis context.
 * @param config - validated row configuration.
 */
export function apply(ctx, config) {
  const resolved = resolveConfig(ctx, config)

  ctx.skills.registerProvider(() => ({
    name: PROVIDER_NAME,
    list: () => Promise.resolve([CANDIDATE]),
    async get() {
      return {
        name: CANDIDATE.name,
        description: CANDIDATE.description,
        whenToUse: CANDIDATE.whenToUse,
        invocation: CANDIDATE.invocation,
        provider: CANDIDATE.provider,
        source: CANDIDATE.source,
        resourceBase: RESOURCE_BASE,
        content: await buildSkillBody(resolved),
      }
    },
  }))

  watchForShadowing(ctx)
}
