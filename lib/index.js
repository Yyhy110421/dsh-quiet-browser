/**
 * dsh-quiet-browser（静默浏览）宿主半身。
 *
 * 目标：DSH 的内置浏览器窗口继续存在、继续加载页面，
 * 但始终压在其他窗口下面，并且不抢键盘焦点。
 *
 * 做法：随宿主启动一个 PowerShell 守护进程，用 Win32 的
 * WS_EX_NOACTIVATE + SetWindowPos(HWND_BOTTOM) 处理标题以
 * "dsh-browser" 开头的窗口；不修改 dsh-builtin-browser，也不改 DSH 本体。
 *
 * 仅 Windows；零第三方依赖。
 */
import { execFile, spawn } from 'node:child_process'
import { existsSync, mkdirSync, readFileSync, renameSync, unlinkSync, writeFileSync } from 'node:fs'
import { dirname, join } from 'node:path'
import { tmpdir } from 'node:os'
import { fileURLToPath } from 'node:url'

export const name = 'quiet-browser'
export const inject = ['webServer']

const HERE = dirname(fileURLToPath(import.meta.url))
const SCRIPT = join(HERE, 'quiet-browser.ps1')
const STOP_FILE = join(tmpdir(), 'dsh-quiet-browser-' + String(process.pid) + '.stop')

const DEFAULT_SETTINGS = {
  enabled: true,
  pollMs: 200,
}

function dshHome() {
  return process.env.DSH_HOME || join(process.env.USERPROFILE || process.env.HOME || process.cwd(), '.dsh')
}

const SETTINGS_FILE = join(dshHome(), 'data', 'quiet-browser.json')

function normalizeSettings(raw) {
  const src = raw && typeof raw === 'object' ? raw : {}
  let pollMs = Number(src.pollMs)
  if (!Number.isFinite(pollMs)) pollMs = DEFAULT_SETTINGS.pollMs
  pollMs = Math.min(5000, Math.max(50, Math.round(pollMs)))
  return {
    enabled: src.enabled !== false,
    pollMs,
  }
}

function readSettings(baseline) {
  let stored = {}
  try {
    stored = JSON.parse(readFileSync(SETTINGS_FILE, 'utf8'))
  } catch {
    stored = {}
  }
  return normalizeSettings({ ...baseline, ...stored })
}

function writeSettings(patch, baseline) {
  const next = normalizeSettings({ ...readSettings(baseline), ...patch })
  mkdirSync(dirname(SETTINGS_FILE), { recursive: true })
  const tmp = SETTINGS_FILE + '.tmp'
  writeFileSync(tmp, JSON.stringify(next, null, 2), 'utf8')
  renameSync(tmp, SETTINGS_FILE)
  return next
}

function runPowerShell(args, timeoutMs = 20000) {
  return new Promise((resolve, reject) => {
    execFile(
      'powershell.exe',
      ['-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', SCRIPT, ...args],
      { windowsHide: true, timeout: timeoutMs, maxBuffer: 2 * 1024 * 1024 },
      (error, stdout, stderr) => {
        if (error) {
          const detail = String(stderr || error.message || '').trim().slice(0, 600)
          reject(new Error('静默浏览引擎调用失败：' + detail))
          return
        }
        resolve(String(stdout || '').trim())
      },
    )
  })
}

/**
 * 插件入口。
 * @param ctx - 宿主上下文。
 * @param config - cordis.patch.yml 里的插件配置。
 */
export function apply(ctx, config) {
  const baseline = normalizeSettings(config || {})
  let child = null
  let childPollMs = 0
  let lastError = ''

  function running() {
    return child !== null && child.exitCode === null
  }

  function status() {
    return {
      running: running(),
      pid: child && child.pid ? child.pid : null,
      pollMs: childPollMs,
      lastError,
    }
  }

  function startWatcher(pollMs) {
    if (process.platform !== 'win32') {
      lastError = '仅支持 Windows。'
      return
    }
    if (running()) return
    try {
      if (existsSync(STOP_FILE)) unlinkSync(STOP_FILE)
    } catch {
      /* noop */
    }
    try {
      const p = spawn(
        'powershell.exe',
        [
          '-NoProfile',
          '-NonInteractive',
          '-ExecutionPolicy',
          'Bypass',
          '-File',
          SCRIPT,
          '-Action',
          'watch',
          '-PollMs',
          String(pollMs),
          '-StopFile',
          STOP_FILE,
        ],
        { windowsHide: true, stdio: ['ignore', 'ignore', 'pipe'] },
      )
      child = p
      childPollMs = pollMs
      lastError = ''
      let stderr = ''
      if (p.stderr) {
        p.stderr.on('data', (chunk) => {
          stderr = (stderr + String(chunk)).slice(-2000)
        })
      }
      p.on('error', (error) => {
        lastError = String(error && error.message ? error.message : error)
        if (child === p) child = null
        console.warn('[quiet-browser] watcher spawn failed:', lastError)
      })
      p.on('exit', (code, signal) => {
        if (child === p) child = null
        if (code !== 0 && code !== null) {
          lastError = '守护进程退出（code ' + String(code) + '）' + (stderr ? '：' + stderr.trim().slice(0, 400) : '')
          console.warn('[quiet-browser] watcher exited:', lastError)
        } else if (signal && p.__quietStop !== true) {
          lastError = '守护进程被信号 ' + String(signal) + ' 结束。'
        }
      })
    } catch (error) {
      lastError = String(error && error.message ? error.message : error)
      console.warn('[quiet-browser] watcher start failed:', lastError)
    }
  }

  async function stopWatcher() {
    try {
      writeFileSync(STOP_FILE, 'stop', 'utf8')
    } catch {
      /* noop */
    }
    const p = child
    child = null
    lastError = ''
    if (p && p.exitCode === null) {
      p.__quietStop = true
      try {
        p.kill()
      } catch {
        /* noop */
      }
    }
    // 让脚本有机会自己退出；随后再跑一次 reset 兜底，确保 NOACTIVATE 被清掉。
    await new Promise((resolve) => setTimeout(resolve, 250))
    try {
      await runPowerShell(['-Action', 'reset'])
    } catch (error) {
      console.warn('[quiet-browser] reset failed:', error && error.message)
    }
    try {
      if (existsSync(STOP_FILE)) unlinkSync(STOP_FILE)
    } catch {
      /* noop */
    }
  }

  async function applySettings() {
    const settings = readSettings(baseline)
    if (settings.enabled) {
      if (!running()) startWatcher(settings.pollMs)
      else if (childPollMs !== settings.pollMs) {
        await stopWatcher()
        startWatcher(settings.pollMs)
      }
    } else if (running()) {
      await stopWatcher()
    }
    return settings
  }

  // 插件加载即生效；插件卸载/重载时停掉守护进程并清掉窗口样式。
  try {
    ctx.effect(
      () => {
        void applySettings().catch((error) => {
          lastError = String(error && error.message ? error.message : error)
          console.warn('[quiet-browser] apply settings failed:', lastError)
        })
        return () => {
          void stopWatcher()
        }
      },
      'quiet-browser: watcher lifecycle',
    )
  } catch (error) {
    console.warn('[quiet-browser] lifecycle hook unavailable:', error && error.message)
  }

  // 设置读写路由：供设置界面读写；改完立即启停守护进程。
  try {
    ctx.inject(['webServer'], (sctx) => {
      const webServer = sctx.webServer
      if (webServer === undefined || typeof webServer.register !== 'function') return
      const dispose = webServer.register({
        kind: 'exact',
        auth: 'required',
        path: '/quiet-browser/settings',
        handler: async (req, res, peer) => {
          const send = (statusCode, body) => {
            res.writeHead(statusCode, { 'content-type': 'application/json; charset=utf-8' })
            res.end(JSON.stringify(body))
          }
          if (!peer || (peer.principal && peer.principal.kind !== 'owner')) {
            send(403, { ok: false, error: 'owner access required' })
            return
          }
          if (req.method === 'GET') {
            send(200, { ok: true, settings: readSettings(baseline), status: status() })
            return
          }
          if (req.method !== 'POST') {
            send(405, { ok: false, error: 'method not allowed' })
            return
          }
          let raw = ''
          try {
            for await (const chunk of req) raw += chunk
          } catch {
            send(400, { ok: false, error: 'bad body' })
            return
          }
          let patch = {}
          try {
            patch = JSON.parse(raw || '{}')
          } catch {
            send(400, { ok: false, error: 'invalid json' })
            return
          }
          try {
            const settings = writeSettings(patch, baseline)
            await applySettings()
            send(200, { ok: true, settings, status: status() })
          } catch (error) {
            send(500, { ok: false, error: String(error && error.message ? error.message : error) })
          }
        },
      })
      if (typeof dispose === 'function') {
        try {
          ctx.effect(() => dispose, 'quiet-browser: settings route')
        } catch {
          /* noop */
        }
      }
    })
  } catch (error) {
    console.warn('[quiet-browser] settings route unavailable:', error && error.message)
  }
}
