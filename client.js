/**
 * dsh-quiet-browser 浏览器半身：设置 → 静默浏览。
 *
 * 读写宿主侧 /quiet-browser/settings；改完立即启停守护进程。
 */
window.__ModuleLoader__.load({
  id: 'dsh-quiet-browser',
  factory(require) {
    const React = require('react')
    const h = React.createElement
    const NS = 'quiet-browser'

    const card = {
      display: 'flex',
      flexDirection: 'column',
      gap: 14,
      padding: '4px 2px 20px',
      maxWidth: 640,
      fontSize: 13,
      lineHeight: 1.55,
      color: 'inherit',
    }
    const row = { display: 'flex', flexDirection: 'column', gap: 6 }
    const label = { fontWeight: 600, opacity: 0.9 }
    const hint = { fontSize: 12, opacity: 0.65 }
    const button = {
      alignSelf: 'flex-start',
      padding: '7px 18px',
      font: 'inherit',
      color: 'inherit',
      background: 'rgba(127,127,127,0.14)',
      border: '1px solid rgba(127,127,127,0.45)',
      borderRadius: 8,
      cursor: 'pointer',
    }

    function Panel() {
      const [state, setState] = React.useState({
        loading: true,
        enabled: true,
        status: null,
        message: '',
        saving: false,
      })

      React.useEffect(() => {
        let alive = true
        fetch('/quiet-browser/settings')
          .then((res) => res.json())
          .then((body) => {
            if (!alive || !body || !body.settings) return
            setState((prev) => ({
              ...prev,
              loading: false,
              enabled: body.settings.enabled !== false,
              status: body.status || null,
            }))
          })
          .catch(() => {
            if (alive) setState((prev) => ({ ...prev, loading: false, message: '读取设置失败：宿主路由不可用。' }))
          })
        return () => {
          alive = false
        }
      }, [])

      function save(enabled) {
        setState((prev) => ({ ...prev, enabled, saving: true, message: '' }))
        fetch('/quiet-browser/settings', {
          method: 'POST',
          headers: { 'content-type': 'application/json' },
          body: JSON.stringify({ enabled }),
        })
          .then((res) => res.json())
          .then((body) => {
            if (!body || body.ok !== true) throw new Error((body && body.error) || '保存失败')
            setState((prev) => ({
              ...prev,
              saving: false,
              enabled: body.settings.enabled !== false,
              status: body.status || null,
              message: enabled ? '已启用：浏览器窗口会留在其他窗口下面。' : '已暂停：浏览器窗口恢复正常。',
            }))
          })
          .catch((error) => {
            setState((prev) => ({
              ...prev,
              saving: false,
              message: '保存失败：' + String(error && error.message ? error.message : error),
            }))
          })
      }

      const statusText = !state.status
        ? ''
        : state.status.running
          ? '守护进程运行中' + (state.status.pid ? '（PID ' + state.status.pid + '）' : '')
          : '守护进程未运行' + (state.status.lastError ? '：' + state.status.lastError : '')

      return h(
        'div',
        { style: card },
        h('div', { style: label }, '静默浏览：浏览器窗口不抢前台、不遮挡'),
        h(
          'div',
          { style: hint },
          'DSH 的内置浏览器窗口仍然存在，页面照常加载、点击、截图；它只是始终压在其他窗口下面，并且不抢键盘焦点。',
        ),
        h(
          'label',
          { style: { display: 'flex', gap: 8, alignItems: 'center', cursor: 'pointer', marginTop: 2 } },
          h('input', {
            type: 'checkbox',
            checked: state.enabled,
            disabled: state.saving || state.loading,
            onChange: (event) => save(event.target.checked),
          }),
          h('span', { style: label }, '启用静默浏览'),
        ),
        h(
          'div',
          { style: row },
          h('div', { style: hint }, '关闭后，浏览器窗口恢复普通行为，方便你手动接管或处理验证码。'),
          h('div', { style: hint }, state.loading ? '读取中…' : state.message || statusText),
        ),
        h(
          'div',
          { style: { ...hint, paddingTop: 4 } },
          '只处理标题以 dsh-browser 开头的窗口；不碰 DSH 主窗口、微信、资源管理器等其他窗口。',
        ),
      )
    }

    return {
      inject: ['slots'],
      apply(ctx) {
        ctx.slots.inject('settings.section', () =>
          ctx.slots.register(
            {
              name: 'settings.section',
              id: NS,
              order: 41,
              label: () => '静默浏览',
            },
            Panel,
          ),
        )
      },
    }
  },
})
