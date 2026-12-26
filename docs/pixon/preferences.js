// 演示偏好只在当前页面有效。连接和文件选择均使用固定示例。
const prefDemo = { disc: 0, audio: 0, cache: '512 MB', language: '简体中文', added: false }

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
      ${prefRow('disc-3', '蓝光原盘', '没有可用的菜单时，自动播放正片。', segment('disc', '蓝光原盘', ['正片', '蓝光菜单']))}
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
      <img src="${art.brand}" width="90" height="90" alt="">
      <h1>欢迎使用 Pixon</h1>
      <p>打开这台 Mac 上的视频或蓝光原盘，<br>也可以连接 Emby，浏览你的私人片库。</p>
      <div class="row">
        <button class="btn primary" data-a="modal:local">${icon('folder-open')}打开本地视频</button>
        <button class="btn" data-a="modal:add">${icon('server')}连接 Emby</button>
      </div>
      <button class="pref-skip" data-a="go:home">先逛逛示例片库 ${icon('arrow-right', 16)}</button>
    </div>
  </section>`

  const libraries = prefDemo.added ? [...sources, '书房影院'] : sources
  return `<section class="pref-main pad">
    <div class="pref-heading"><h2>Emby 媒体库</h2>
      <button class="btn primary" data-a="modal:add">${icon('plus', 17)}添加来源</button>
    </div>
    <div class="pref-group pref-sources">${libraries.map((name, i) => {
      const offline = i === 1 && state.offline
      const detail = ['cinema.example', 'living.example', 'studio.example'][i]
      return prefRow('server', name, detail, `
        <span class="pref-status ${offline ? 'pref-warning' : ''}">${offline ? '离线' : '已连接'}</span>
        <button class="btn" data-a="${offline ? 'pref-retry' : 'pref-test:' + name}">${offline ? '重新连接' : '检查连接'}</button>`)
    }).join('')}</div>
    ${state.offline ? `<div class="pref-alert" role="status">${icon('wifi-off')}<div>${sources[1]} 暂时无法访问<p>请检查网络和服务器。其他来源和本地视频仍可播放。</p></div></div>`
      : '<p class="pref-note">已连接的作品会一起显示在媒体库里。同一部作品的不同版本可以在详情页切换。</p>'}
    <div class="pref-heading"><h2>这台 Mac</h2></div>
    <div class="pref-group pref-sources">
      ${prefRow('folder-open', '本地播放', '打开视频文件或蓝光原盘目录。', '<button class="btn" data-a="modal:local">选择文件</button>')}
    </div>
  </section>`
}

function prefCheck(stage) {
  const error = stage === 'fail'
  const ready = stage === 'ready'
  return `<div role="status" class="pref-result ${error ? 'pref-warning' : ''}">
    ${error ? icon('wifi-off', 16) + '连接超时，请检查网络后重试。' : ready ? icon('circle-check', 16) + '连接成功，可以添加到媒体库。' : ''}
  </div><div class="row">
    ${!stage ? '<button class="pref-link" data-a="pref-check:fail">模拟连接超时</button>' : ''}
    <div class="spacer"></div><button class="btn" data-a="close">取消</button>
    <button class="btn primary" data-a="${ready ? 'pref-add' : 'pref-check:ready'}">${ready ? '添加到媒体库' : error ? '重试' : '检查连接'}</button>
  </div>`
}

function prefDialog(page) {
  const local = page === 'local'
  return `<div class="pref-dialog">
    <div class="row"><h2 class="spacer">${local ? '打开本地视频' : '连接 Emby'}</h2>
      <button class="icon-btn" aria-label="关闭" data-a="close">${icon('x')}</button>
    </div>
    ${local ? `<p>选择一个示例开始播放。不会读取这台 Mac 上的文件。</p>
      <div class="pref-group">
        <button data-a="playlocal:inter">${prefRow('file-video', '视频文件', '星际穿越.mkv', icon('chevron-right', 17))}</button>
        <button data-a="playlocal:dune1">${prefRow('disc-3', '蓝光原盘目录', '沙丘 / BDMV', icon('chevron-right', 17))}</button>
      </div>` : `<p>使用示例账户体验连接流程，无需输入真实密码。</p>
      <dl class="pref-fields">
        <dt>媒体库名称</dt><dd>书房影院</dd>
        <dt>服务器地址</dt><dd>https://studio.example</dd>
        <dt>用户名</dt><dd>demo</dd>
        <dt>密码</dt><dd>••••••••</dd>
      </dl>
      <div class="pref-check">${prefCheck()}</div>`}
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
    closeModal()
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
