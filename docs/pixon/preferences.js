// 偏好和连接仅供演示，不向服务器发送请求。
const prefDemo = { disc: 0, audio: 0, cache: '512 MB', language: '简体中文', added: false }
const prefHosts = ['cinema.example', 'living.example', 'studio.example']

function prefRow(symbol, title, detail, control) {
  return `<div class="pref-row">
    ${icon(symbol, 20)}
    <div class="spacer"><strong>${title}</strong><p>${detail}</p></div>
    ${control}
  </div>`
}

function prefSettings() {
  function segment(key, label, choices, value = prefDemo[key]) {
    return `<div class="segment" role="group" aria-label="${label}">${choices.map((choice, index) =>
      `<button data-a="pref-value:${key}-${index}" class="${index === value ? 'active' : ''}" aria-pressed="${index === value}">${choice}</button>`
    ).join('')}</div>`
  }
  function toggle(key, label, value) {
    return `<button data-a="pref-toggle:${key}" class="pref-switch" role="switch" aria-label="${label}" aria-checked="${value}"></button>`
  }
  function select(key, label, choices) {
    return `<select class="pref-select" aria-label="${label}" onchange="prefDemo.${key} = this.value">${choices.map(choice =>
      `<option ${choice === prefDemo[key] ? 'selected' : ''}>${choice}</option>`).join('')}</select>`
  }
  return `<section class="pref-main pad">
    <div class="pref-heading"><h2>播放</h2><span>下次播放生效</span></div>
    <div class="pref-group">
      ${prefRow('list-video', '自动播放下一集', '片尾倒计时结束后继续播放，可随时取消。', toggle('autoNext', '自动播放下一集', state.autoNext))}
      ${prefRow('disc-3', '蓝光原盘', '服务器上的原盘没有可用菜单时，自动播放正片。', segment('disc', '蓝光原盘', ['正片', '蓝光菜单']))}
      ${prefRow('volume-2', '音频输出', prefDemo.audio ? '适合支持多声道的音响，最多保留 7.1 声道。' : '适合大多数电视和回音壁，转换时最高 5.1 声道。', segment('audio', '音频输出', ['兼容', '无损']))}
      ${prefRow('hard-drive', '磁盘缓存上限', '普通视频和原盘共用这部分空间。', select('cache', '磁盘缓存上限', ['96 MB', '128 MB', '256 MB', '512 MB', '1 GB', '2 GB']))}
    </div>
    <div class="pref-heading"><h2>外观</h2></div>
    <div class="pref-group">
      ${prefRow('sun-moon', '窗口外观', '播放画面始终使用深色背景。', segment('light', '窗口外观', ['深色', '浅色'], Number(state.light)))}
    </div>
    <div class="pref-heading"><h2>逐句学习</h2></div>
    <div class="pref-group">
      ${prefRow('captions', '学习字幕', '不影响普通观影时的字幕。', segment('mode', '学习字幕', ['双语', '英文', '遮挡'], state.mode))}
      ${prefRow('pause', '每句结束时暂停', '开启后会关闭单句循环，方便跟读。', toggle('hold', '每句结束时暂停', state.hold))}
    </div>
    <div class="pref-heading"><h2>影视资料</h2></div>
    <div class="pref-group">
      ${prefRow('languages', '片名与简介语言', '下次更新影视资料时生效。', select('language', '片名与简介语言', ['简体中文', '繁體中文', 'English']))}
      ${prefRow('images', 'TMDB 资料服务', '提供海报、剧情简介和演职员信息。', '<button class="btn" data-a="pref-test:TMDB">检查连接</button>')}
    </div>
  </section>`
}

function preferences(page) {
  if (page === 'settings') return prefSettings()
  if (page === 'welcome') return `<section class="pref-welcome" style="--pref-image:url('${art.hero}')">
    <div>
      <h1><img src="${art.brand}" alt="">映白</h1>
      <p>从上次看到的地方继续。<br>遇到喜欢的台词，随时停下来学一句。</p>
      <div class="row">
        <button class="btn primary" data-a="modal:add">${icon('server')}连接 Emby</button>
        <button class="btn glass" data-a="go:home">浏览示例片库 ${icon('arrow-right', 16)}</button>
      </div>
    </div>
  </section>`

  const libraries = prefDemo.added ? [...sources, '书房影院'] : sources
  const counts = [ids.length - secondary.length, secondary.length + alternate.length, 0]
  return `<section class="pref-main pad">
    <div class="pref-heading"><h2>Emby 服务器</h2>
      <button class="btn primary" data-a="modal:add">${icon('plus', 17)}添加来源</button>
    </div>
    <div class="pref-group pref-sources">${libraries.map((name, i) => {
      const offline = i === 1 && state.offline
      const detail = prefHosts[i] + (offline ? '' : '　·　' + (counts[i] ? counts[i] + ' 部作品' : '暂无作品'))
      return prefRow(offline ? 'wifi-off' : 'server', name, detail, `
        <span class="pref-status ${offline ? 'pref-warning' : ''}">${offline ? '已离线' : '已连接'}</span>
        <button class="btn ${offline ? 'pref-retry' : ''}" data-a="${offline ? 'pref-retry' : 'pref-test:' + name}">${offline ? '重新连接' : '检查连接'}</button>`)
    }).join('')}</div>
    ${state.offline ? `<div class="pref-alert pref-warning" role="status">${icon('circle-alert')}<div><strong>暂时连不上${sources[1]}</strong><p>请检查网络和服务器后再试。其他来源仍可播放，观看记录已保留。</p></div></div>` : ''}
    <div class="row pref-note">
      <p class="spacer">同一部作品只显示一次，在详情页可以切换片源。</p>
      <button class="row plain" data-a="go:library">浏览媒体库 ${icon('arrow-right', 16)}</button>
    </div>
  </section>`
}

function prefCheck(stage) {
  const ready = stage === 'ready'
  const message = ready ? '连接成功，可以添加到媒体库。' : '连接超时，请检查网络和服务器后重试。'
  return `${stage ? `<div class="pref-alert ${ready ? 'pref-online' : 'pref-warning'}" role="status">
    ${icon(ready ? 'circle-check' : 'wifi-off', 17)}${message}
  </div>` : ''}<div class="row">
    ${!stage ? '<button class="plain muted" data-a="pref-check:fail">模拟连接超时</button>' : ''}
    <div class="spacer"></div><button class="btn" data-a="close">取消</button>
    <button class="btn primary" data-a="${ready ? 'pref-add' : 'pref-check:ready'}">${ready ? '添加到媒体库' : stage ? icon('rotate-ccw', 16) + '重新连接' : '检查连接'}</button>
  </div>`
}

function prefDialog(stage = '') {
  const first = state.page === 'welcome'
  return `<div class="pref-dialog">
    <div class="row"><img src="${art.brand}" alt=""><h2 class="spacer">连接 Emby</h2>
      <button class="icon-btn" aria-label="关闭" data-a="close">${icon('x')}</button>
    </div>
    <p>使用示例账户演示连接，无需输入真实密码。</p>
    <dl class="pref-fields">
      <dt>来源名称</dt><dd>${first ? sources[0] : '书房影院'}</dd>
      <dt>服务器地址</dt><dd>https://${prefHosts[first ? 0 : 2]}</dd>
      <dt>用户名</dt><dd>demo</dd>
      <dt>密码</dt><dd>••••••••</dd>
    </dl>
    <div class="pref-check">${prefCheck(stage)}</div>
  </div>`
}

function prefAction(action, arg) {
  if (action === 'pref-test') return notify(arg + ' 连接正常')
  if (action === 'pref-check') {
    const check = document.querySelector('.pref-check')
    check.innerHTML = prefCheck(arg)
    check.querySelector('.primary').focus()
    return
  }
  if (action === 'pref-add') {
    if (state.page === 'welcome') {
      go('home')
      return notify('已连接' + sources[0])
    }
    const added = prefDemo.added
    prefDemo.added = true
    go('sources')
    return notify(added ? '书房影院已在列表中' : '已添加书房影院')
  }
  if (action === 'pref-retry') {
    state.offline = false
    render()
    return notify(sources[1] + ' 已恢复连接')
  }
  if (action === 'pref-toggle') {
    state[arg] = !state[arg]
    if (arg === 'hold' && state.hold) state.loop = 0
  }
  if (action === 'pref-value') {
    const [key, value] = arg.split('-')
    if (key === 'light') state.light = value === '1'
    else if (key === 'mode') state.mode = Number(value)
    else prefDemo[key] = Number(value)
  }
  render()
  document.querySelector(`[data-a="${action}:${arg}"]`)?.focus({ preventScroll: true })
}
