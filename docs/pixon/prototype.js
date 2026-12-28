const root = document.querySelector('#app')
const overlay = document.querySelector('#overlay')
const iconBase = 'https://cdn.jsdelivr.net/npm/lucide-static@0.468.0/icons/'
function icon(name, size = 19) {
  return `<i class="glyph" aria-hidden="true" style="--s:${size}px;--mask:url('${iconBase}${name}.svg')"></i>`
}
const escapeText = s => s.replaceAll('&','&amp;').replaceAll('<','&lt;').replaceAll('>','&gt;').replaceAll('"','&quot;')
const img = (k,c='') => `<img class="${c}" src="${art[k]}" alt="" draggable="false">`
const btn = (a, content, c='btn', label='') => `<button data-a="${a}" class="${c}" ${label ? 'aria-label="'+label+'" title="'+label+'"' : ''}>${content}</button>`
const ib = (a,i,label,size=19,c='') => btn(a,icon(i,size),'icon-btn '+c,label)
const segment = (a,options,selected) => '<div class="segment">'+options.map((o,i)=>btn(a+':'+i,o,i===selected?'active':'')).join('')+'</div>'
const time = t => [Math.floor(t / 3600),Math.floor(t / 60)%60,Math.floor(t)%60].slice(t>=3600?0:1).map(n=>String(n).padStart(2,'0')).join(':')
const lengthText = n => (n >= 60 ? Math.floor(n/60)+' 小时 ' : '') + n%60+' 分钟'
const title = id => titles[id][0]
const epName = (ep) => '第 '+Math.floor(ep/10)+' 季 · 第 '+ep%10+' 集'
const epInfo = (id,ep=currentEp[id]) => episodes[id][Math.floor(ep/10)-1][ep%10-1]
const duration = id => 60*(titles[id][4] || epInfo(id)[1])
const progress = id => Math.min(100,(timeline[id]||0)*100/duration(id))
const saved = new Set(['br','dune1','bear','nemo','gump','ted'])
const words = new Set([0,1,5,7])
const lines = new Set([2,5,7])
const state = {page:'home', id:'inter', season:1, hero:0, offset:0, light:false, offline:false, autoNext:true, collapsed:false,
  kind:0, filters:[0,0,0], sorting:0, list:false, query:'', notes:0, day:26, level:0, tracks:[0,1,0], line:4,
  speed:1, paused:true, muted:false, loop:0, hold:false, mode:0, answer:false, queue:[...words]}
const stack = []
const positions = {}
const versions = {}
const watchOrder = Object.keys(timeline)
const finished = id => timeline[id]>=duration(id)
const inProgress = id => timeline[id]>0 && !finished(id)
const featured = () => [...new Set([watchOrder[0],'inter','br','ted','sev',...watchOrder,...recent])]
  .filter(id=>connected(id)&&!finished(id)).slice(0,3)
const episodeTimes = {}
const episodeTime = (id,n) => n===currentEp[id] ? timeline[id] : episodeTimes[id+n]||0
function selectEpisode(id,n) {
  episodeTimes[id+currentEp[id]]=timeline[id]
  timeline[id]=episodeTime(id,n)
  currentEp[id]=n
}
let toastTimer
function notify(text) {
  const target = document.querySelector('#toast')
  target.textContent = text
  target.className = 'show'
  clearTimeout(toastTimer)
  toastTimer = setTimeout(()=>target.className='',2000)
}
const navigation = [
  ['home','house','首页'],['library','layout-grid','媒体库'],['later','bookmark','稍后看'],['history','history','观看记录'],
  ['study','message-square-quote','学习空间'],['sources','server','媒体来源'],['settings','settings','设置']
]
function sidebar() {
  const parent = state.page==='detail'?stack.find(item=>item.page!=='detail')?.page||'library':state.page
  const selected = ['notes','calendar','review','discover'].includes(parent)?'study':parent
  return `<aside>
  <div class="window row"><div class="traffic"><b></b><b></b><b></b></div><span class="spacer"></span>${ib('collapse','panel-left','切换侧栏',17)}</div>
  ${btn('modal:guide',img('brand')+'<strong>映白</strong>','brand','设计稿目录 · G')}
  <nav>${navigation.map(([key,i,txt],n)=>
    (n===0?'<small>浏览</small>':n===2?'<small>我的</small>':n===5?'<div class="spacer"></div>':'')+
    btn('go:'+key,icon(i,19)+'<span>'+txt+'</span>'+(key==='later'&&saved.size?'<span class="quantity">'+saved.size+'</span>':'')+
      (key==='sources'&&state.offline?icon('circle-alert',14):''),'nav-item '+(selected===key?'active':''),txt)
  ).join('')}</nav></aside>`
}
function toolbar() {
  const p=state.page
  const back=['search','detail','review','system','brand'].includes(p)
  return `<header class="row ${p==='home'||p==='detail'?'on-art':''}">
    ${back?ib('back','chevron-left','返回',22,p==='detail'?'glass':''):''}
    ${['home','detail','search'].includes(p)?'':'<h1>'+(['study','calendar','notes','discover'].includes(p)?'学习空间':boards.find(b=>b[0]===p)[1])+'</h1>'}
    ${p==='search'?`<input class="search-field" type="search" placeholder="搜索片名、英文名或台词" aria-label="搜索" value="${escapeText(state.query)}">${btn('back','取消','plain muted')}`:
      '<span class="spacer"></span>'+btn('go:search',icon('search',16)+'<span>搜索</span><kbd>⌘ K</kbd>','quick-search')}
  </header>`
}
function bookmark(id) {
  return ib('bookmark:'+id,saved.has(id)?'bookmark-check':'bookmark',saved.has(id)?'移出稍后看':'加入稍后看',20,'glass round '+(saved.has(id)?'accent':''))
}
function playButton(id) {
  let text = finished(id)?'重新播放':inProgress(id)?'继续播放':'播放'
  if (episodes[id]) text+=' · '+epName(currentEp[id])
  return btn('play:'+id,icon('play',17)+text+(inProgress(id)?'<span>'+time(timeline[id])+'</span>':''),'btn primary play-btn')
}
function meta(id) {
  const [,,year,genre,mins]=titles[id]
  return `<div class="meta row">${year}<b></b>${mins?lengthText(mins):'2 季'}<b></b>${genre}
  ${quality(id).startsWith('1080')?'<em>HD</em>':'<em>4K</em><em>HDR</em>'}</div>`
}
function hero(id,detail=false) {
  const [cn,en,,,,cover,intro]=titles[id]
  return `<section class="hero ${detail?'expanded':''} ${id}">
    ${img(cover,'backdrop')}
    <div class="herotext">
      <div class="original">${en.toUpperCase()}</div>
      <h1>${cn}</h1>
      ${meta(id)}
      ${detail?'<p>'+intro+'</p>':''}
      <div class="row actions">${playButton(id)}
      ${detail?btn('modal:versions',icon('layers',17)+quality(id).split(' ')[0]+' · '+sources[source(id)]+icon('chevron-down',15),'btn glass'):
      btn('detail:'+id,icon('info',17)+'影片详情','btn glass')}
      ${bookmark(id)}</div>
    </div>
    ${detail?'':`<div class="pager row">${ib('slide:-1','chevron-left','上一部',17,'glass round')}
    ${featured().map((k,i)=>btn('hero:'+i,'<b></b>',i===state.hero?'current':'',title(k))).join('')}
    ${ib('slide:1','chevron-right','下一部',17,'glass round')}</div>`}
  </section>`
}
function resumeCard(id) {
  const ep=currentEp[id]
  const cardArt = id==='inter'?'is3':ep?id+ep:titles[id][5]
  const left=Math.ceil((duration(id)-timeline[id])/60)
  return `<article class="resume">
    ${btn('play:'+id,img(cardArt)+'<span class="hover-play">'+icon('circle-play',36)+'</span><span class="bar"><b style="width:'+progress(id)+'%"></b></span>','still',(left?'继续播放':'重新播放')+title(id))}
    <div class="row caption">${btn('detail:'+id,title(id),'plain card-title')}
      <span class="spacer"></span>${ib('menu:'+id,'ellipsis','更多操作',17)}
    </div>
    <div class="sub">${ep?epName(ep)+'　·　':''}${left?'还剩 '+left+' 分钟':'已看完'}</div>
  </article>`
}
function poster(id) {
  const [cn,,y,genre]=titles[id]
  return btn('detail:'+id,`<div class="cover">${img(id+'-p')}${saved.has(id)&&state.page==='later'?'<span>'+icon('bookmark-check',16)+'</span>':''}</div>
    <div class="card-title">${cn}</div><div class="sub">${y}　${genre.split(' · ')[0]}</div>`,'poster')
}
function heading(name,action,extra='') {
  return `<div class="row section-title">${btn(action,'<h2>'+name+'</h2>'+icon('chevron-right',19),'plain row')}<div class="spacer"></div>${extra}</div>`
}
const connected = id => !state.offline || !secondary.includes(id)
function home() {
  const current=featured()[state.hero]||featured()[0]||watchOrder[0]
  const playing = watchOrder.filter(id=>inProgress(id) && id!==current && connected(id))
  const i = state.offset % (playing.length||1)
  return hero(current)+`<div class="pad home-rows">
    ${playing.length?heading('继续观看','go:history',ib('shelf:-1','chevron-left','上一组',18)+ib('shelf:1','chevron-right','下一组',18))+
      '<div class="strip">'+playing.slice(i).concat(playing.slice(0,i)).slice(0,4).map(resumeCard).join('')+'</div>':''}
    ${heading('最近入库','go:library')}<div class="posters line">${recent.filter(connected).slice(0,6).map(poster).join('')}</div>
    ${heading('稍后看','go:later')}<div class="posters line">${[...saved].filter(connected).slice(0,6).map(poster).join('')}</div></div>`
}
function source(id) { return state.offline?0:versions[id] || +secondary.includes(id) }
const filterOptions = [['所有来源',...sources],['全部类型','科幻','剧情','动画','喜剧','悬疑'],['全部进度','未开始','观看中','已看完']]
const sorts=['最近入库','上映年份','片名顺序']
function results() {
  const [s,g,w]=state.filters
  const matches=recent.filter(id=> connected(id) && (!state.kind||state.kind===(episodes[id]?2:1))
    && (!s||(!state.offline&&alternate.includes(id))||source(id)===s-1)
    && (!g||titles[id][3].includes(filterOptions[1][g])) && (!w||w===(finished(id)?3:inProgress(id)?2:1)))
  if(state.sorting===1) matches.sort((a,b)=>titles[b][2]-titles[a][2])
  if(state.sorting===2) matches.sort((a,b)=>title(a).localeCompare(title(b),'zh'))
  return matches
}
function emptyBox(i,heading,desc,action,label) {
  return `<div class="empty">${icon(i,42)}<h2>${heading}</h2><p>${desc}</p>${action?btn(action,label):''}</div>`
}
function listing(items) {
  return state.list?items.map(id=>btn('detail:'+id,img(id+'-p')+'<strong>'+title(id)+'</strong><span class="spacer"></span>'+titles[id][2]+'<span>'+titles[id][3]+'</span>'+icon('chevron-right',17),'media-row row')).join(''):
    '<div class="posters">'+items.map(poster).join('')+'</div>'
}
function library() {
  const items=results()
  const n=state.filters.filter(Boolean).length
  return `<div class="pad"><div class="row library-tools">
    ${segment('kind',['全部','电影','剧集'],state.kind)}<span class="muted">${items.length} 部</span>
    <div class="spacer"></div>${btn('modal:sort',icon('arrow-down-wide-narrow',16)+sorts[state.sorting],'btn quiet')}
    ${btn('modal:filter',icon('sliders-horizontal',16)+'筛选'+(n?' · '+n:''),'btn quiet '+(n?'accent':''))}
    ${ib('list',state.list?'grid-3x3':'list',state.list?'切换到海报':'切换到列表')}</div>
    ${n?'<div class="row tags">'+state.filters.map((f,j)=>f?btn('filter:'+j+'-0',filterOptions[j][f]+icon('x',13),'btn quiet'):'').join('')+btn('clear','清空筛选','plain muted')+'</div>':''}
    ${items.length?listing(items):emptyBox('sliders-horizontal','没有符合条件的作品','试试减少筛选条件。','clear','清空筛选')}</div>`
}
function searchResults() {
  const q=state.query.trim().toLowerCase()
  if(!q) return heading('最近观看','go:history')+'<div class="strip">'+watchOrder.filter(connected).slice(0,4).map(resumeCard).join('')+'</div>'
  const matches=ids.filter(id=>connected(id)&&titles[id].slice(0,2).some(v=>v.toLowerCase().includes(q)))
  const clips=[...lines].filter(i=>dialogue[i].slice(1,3).some(t=>t.toLowerCase().includes(q)) || title('inter').includes(q))
  return [false,true].map(show=>{
    const set=matches.filter(id=>!!episodes[id]===show)
    if (!set.length) return ''
    const id=set[0]
    return '<h2>'+(show?'剧集':'电影')+' <small>'+set.length+'</small></h2>'+(set.length===1?
      `<div class="row best-match">${btn('detail:'+id,img(titles[id][5]),'still',title(id))}<div>
       <h1>${title(id)}</h1>${meta(id)}<div class="row actions">${playButton(id)}${btn('detail:'+id,'影片详情')}</div></div></div>`:
      '<div class="posters">'+set.map(poster).join('')+'</div>')
  }).join('')+(clips.length?'<h2>收藏台词 <small>'+clips.length+'</small></h2>'+clips.map(i=>noteRow(i,true)).join(''):'')||
    emptyBox('search-x','没有找到“'+escapeText(state.query)+'”',state.offline?'仅搜索了在线来源，客厅媒体库暂时离线。':'试试英文片名或更短的关键词。',state.offline?'go:sources':'resetQuery',state.offline?'查看媒体来源':'清空搜索')
}
function detail(id) {
  const eps = episodes[id]
  const more = ids.filter(k=>k!==id&&connected(k)).slice(0,6)
  return hero(id,true)+'<div class="pad">'+(eps?`
    <div class="row season"><h2>选集</h2>${segment('season',['第 1 季','第 2 季'],state.season-1)}<span class="spacer"></span><span class="muted">本季已入库 5 集</span></div>
    <div class="episodes">${eps[state.season-1].map(([t,len],i)=>{
      const n = state.season*10+i+1
      const elapsed=episodeTime(id,n)
      const active=n===currentEp[id] && elapsed>0
      return btn('episode:'+n,`<div class="still">${img(id+n)}<span class="runtime">${len} 分钟</span>
      ${elapsed?'<span class="bar"><b style="width:'+elapsed*100/(60*len)+'%"></b></span>':''}</div>
      <div class="card-title ${active?'accent':''}">${i+1}. ${t}</div><div class="sub">${elapsed>=len*60?'已看完':elapsed?'已看至 '+time(elapsed):'播放本集'}</div>`,'episode')
    }).join('')}</div>`:`
    <div class="row fact">${icon('film',22)}<div><strong>${sources[source(id)]}</strong><p class="muted">${quality(id)}　·　${id==='untouch'?'法语':'英语'}　·　中文字幕</p></div><span class="spacer"></span>
    ${id==='inter'&&!source(id)?btn('disc',icon('disc-3',17)+'原盘菜单','btn quiet'):''}
    ${inProgress(id)?btn('restart','从头播放','btn quiet'):''}</div>`)+
    heading('更多影片','go:library')+'<div class="posters line">'+more.map(poster).join('')+'</div></div>'
}
function quality(id) {
  return ['untouch','gump','hunting','nemo'].includes(id)||(alternate.includes(id)&&source(id))?'1080p · 5.1':'4K HDR · 7.1'
}

const trackNames=[['英语 · 7.1','普通话 · 5.1'],['关闭','简体中文','英语'],['关闭','英语','简体中文']]
const chapterList = [[0,'告别地球','is4'],[2892,'米勒星球','hero'],[4630,'冰封世界','is3'],[7020,'引力弹弓','is9']]
const isDisc = () => state.id==='inter'&&!source(state.id)
function panelHeading(text,a) {
  return '<div class="row"><h2>'+text+'</h2><span class="spacer"></span>'+ib(a,'x','关闭')+'</div>'
}
function playerPanel() {
  const p = state.panel
  if(!p) return ''
  if(p==='disc') return `<div class="disc-panel"><p class="original">${titles[state.id][1].toUpperCase()}</p>
    <h1>${title(state.id)}</h1>${btn('panel:','播放正片','btn primary')}${btn('panel:chapters','选择章节')}${btn('panel:tracks','语言设置')}
    <small>蓝光菜单示意　·　Esc 返回正片</small></div>`
  const tracks=p==='tracks'
  return `<div class="sheet">${panelHeading(tracks?'音轨与字幕':'原盘与章节','panel:')}
    ${tracks?['音轨','主字幕','副字幕'].map((name,i)=>`
      <small>${name}</small>${trackNames[i].map((t,j)=>choice('track:'+i+'-'+j,t,state.tracks[i]===j)).join('')}`).join(''):`
      ${btn('panel:disc',icon('disc-3')+'打开蓝光菜单','btn')}<small>章节</small>
      ${chapterList.map(([sec,t,k],i)=>btn('seek:'+sec,img(k)+'<div>'+(i+1)+'　'+t+'<div class="sub">'+time(sec)+'</div></div>','row chapter '+(state.time>=sec&&state.time<(chapterList[i+1]?.[0]||Infinity)?'accent':''))).join('')}`}
    </div>`
}
function learningPanel() {
  const [,,,w,meaning]=dialogue[state.line]
  const savedWord=words.has(state.line)
  return `<section class="transcript">
    ${panelHeading('逐句学习','learn')}
    <div class="row learn-tools">${segment('mode',['双语','英文','遮挡'],state.mode)}<span class="spacer"></span>
      ${ib('hold','timer','句末暂停',17,state.hold?'accent':'')}</div>
    <div class="sentences">
      ${dialogue.map(([t,e,c,word],i)=>{
        const active=i===state.line
        const phrase=state.mode===2&&(!active||state.reveal!==i)?'••••••　••••••':active?e.replace(word,btn('word',word,'term')):e
        return `<div class="sentence ${active?'playing':''}">
          <button class="line-hit" data-a="line:${i}" aria-label="听第 ${i+1} 句"></button>
          <div class="stamp">${time(t)}</div><div><strong>${phrase}</strong>${state.mode===0?'<p>'+c+'</p>':''}</div>
          ${ib('saveLine:'+i,lines.has(i)?'bookmark-check':'bookmark',lines.has(i)?'移出笔记':'收藏这句',16,lines.has(i)?'accent':'')}</div>`
      }).join('')}
    </div>
    ${state.lookup?`<div class="lookup"><div class="row"><h2>${w}</h2><div class="spacer"></div>${ib('word','x','收起释义',16)}</div>
      <p>${meaning}</p>${btn('saveWord',icon(savedWord?'check':'plus',16)+(savedWord?'已加入生词本':'加入生词本'),'btn')}</div>`:''}
    <div class="study-controls row">${btn('loop',icon('repeat-1',18)+['单句循环','循环 3 遍','循环 5 遍','一直循环'][state.loop],'plain row '+(state.loop?'accent':''))}
    <span class="spacer"></span>${ib('move:-1','skip-back','上一句',18)}${ib('move:0','rotate-ccw','重听本句',18)}${ib('move:1','skip-forward','下一句',18)}</div>
  </section>`
}
function player() {
  const { id,learn,line,paused,tracks,speed,muted }=state
  const t=state.time, total=duration(id), pct=t*100/total
  const series=episodes[id]
  const next=series&&currentEp[id]%10<5&&state.autoNext&&!state.stay&&total-t<=10
  let pic=series?id+currentEp[id]:titles[id][5]
  if (id==='inter'&&!learn) pic=t<1800?'is4':t<4630?'hero':t<7020?'is3':'is9'
  let text=dialogue[line].slice(1,3)
  if(id!=='inter') text=['We still have time.','我们还有时间。']
  const captions = learn ? (state.mode===2&&state.reveal!==line?['•••••　•••••']:text.slice(0,state.mode===0?2:1)):
    [tracks[1]?text[2-tracks[1]]:'',tracks[2]?text[tracks[2]-1]:''].filter(Boolean)
  return `<section class="player ${learn?'with-study':''}"><div class="stage">
    <div class="frame">${img(pic)}<button aria-label="${paused?'播放':'暂停'}" class="surface" data-a="pause"></button></div>
    <div class="row player-title">${ib('back','chevron-left','返回',23,'glass round')}<div><h3>${title(id)}</h3><small>${series?epName(currentEp[id]):sources[source(id)]+'　·　'+quality(id)}</small></div>
      <div class="spacer"></div>${id==='inter'?btn('learn',icon('book-open',17)+(learn?'收起学习':'逐句学习'),'btn glass '+(learn?'accent':'')):''}
    </div>
    ${next?`<div class="next row">${img(id+(currentEp[id]+1))}<div><strong>第 ${currentEp[id]%10+1} 集　${epInfo(id,currentEp[id]+1)[0]}</strong>
      <div class="sub">${Math.ceil(total-t)} 秒后自动播放</div></div>${btn('episode:'+(currentEp[id]+1),'立即播放','btn primary')}${ib('stay','x','看完片尾')}</div>`:''}
    <div class="captions">${captions.map(c=>'<p>'+c+'</p>').join('')}</div>
    <div class="controls">
      <div class="row"><span>${time(t)}</span><input aria-label="播放进度" type="range" min="0" max="${total}" value="${t}" style="--pct:${pct}%"><span>${time(total)}</span></div>
      <div class="transport">
        <div class="row">${ib('mute',muted?'volume-x':'volume-2',muted?'取消静音':'静音',21)}${btn('speed',speed+'×','icon-btn')}</div>
        <div class="row">${ib('skip:-10','rotate-ccw','后退 10 秒',23)}${ib('pause',paused?'play':'pause',paused?'播放':'暂停',28,'play-key')}${ib('skip:10','rotate-cw','前进 10 秒',23)}</div>
        <div class="row">${isDisc()?ib('panel:chapters','disc-3','原盘与章节',22):''}${series?ib('modal:episodeList','list-video','选集',22):''}${ib('panel:tracks','captions','音轨与字幕',24)}
        ${ib('full',document.fullscreenElement?'minimize':'maximize','全屏',20)}</div>
      </div>
    </div>${playerPanel()}
  </div>${learn?learningPanel():''}</section>`
}

function noteRow(i,sentence) {
  const [t,en,cn,word,meaning]=dialogue[i]
  return `<div class="note-row row">${ib('clip:'+i,'play','回放原句',16,'round')}
    <div class="spacer"><strong>${sentence?en:word}</strong><p>${sentence?cn:meaning}</p></div>
    ${btn('jump:'+i,'星际穿越　'+time(t)+icon('arrow-up-right',15),'plain row muted')}
    ${ib((sentence?'saveLine:':'removeWord:')+i,'bookmark-check','移出笔记',17,'accent')}</div>`
}
function studyPage(p) {
  if(p==='review') return review()
  const tabs=[['study','在学'],['notes','笔记'],['calendar','学习日历'],['discover','按难度选片']]
  const tabsHTML = `<div class="row study-nav">${tabs.map(([k,t])=>btn('go:'+k,t,p===k?'chosen':'')).join('')}
    <div class="spacer"></div>${p!=='study'&&words.size?btn('review','开始复习　'+words.size,'btn primary'):''}</div>`
  let content
  if(p==='study') {
    content=`<div class="studying">${img('is3')}<div><small>上次学到　${time(dialogue[state.line][0])}</small>
    <h1>星际穿越</h1><p>${dialogue[state.line][1]}</p>${btn('jump:'+state.line,icon('play',16)+'继续学习','btn primary')}</div></div>
    <div class="row review-invite">${icon('layers',26)}<div><h3>今日复习</h3><p class="muted">${words.size?'用电影原声复习 '+words.size+' 个单词':'今天暂时没有要复习的单词'}</p></div>
    <div class="spacer"></div>${words.size?btn('review','开始复习'+icon('arrow-right',16)):''}</div>
    ${heading('最近收藏','go:notes')}${[...lines].reverse().slice(0,3).map(i=>noteRow(i,true)).join('') || '<p class="muted">在播放中按 F 收藏当前台词。</p>'}`
  } else if(p==='discover') {
    content=segment('level',levels,state.level)+[true,false].map(available=>{
      const items=Object.keys(picks).filter(k=>!!titles[k]===available&&(!state.level||picks[k][1]===state.level))
      if(!items.length) return ''
      return '<h2 class="recommend">'+(available?'片库已有':'更多推荐 · 暂未入库')+'</h2><div class="strip">'+items.map(k=>{
        const [name,level,reason]=picks[k]
        return btn((available?'detail:':'missing:')+k,`<div class="still">${img(available?titles[k][5]:k)}<span class="runtime">${levels[level]}</span></div><div class="card-title">${name}</div><div class="sub">${reason}</div>`,'episode')
      }).join('')+'</div>'
    }).join('')
  } else if(p==='notes') {
    const items=[...(state.notes?lines:words)].reverse()
    content=`<div class="row notes-head">${segment('notes',['生词  '+words.size,'台词  '+lines.size],state.notes)}
    <div class="spacer"></div><small>最近收藏在前</small></div>
    ${items.map(i=>noteRow(i,!!state.notes)).join('')||emptyBox('bookmark','还没有收藏','逐句学习时，点词可查释义，按 F 收藏整句。','jump:4','试试逐句学习')}`
  } else {
    const days={1:12,3:18,4:9,6:25,9:12,11:16,13:14,15:6,16:19,17:21,20:25,21:35,23:9,25:15,26:18}
    const day=state.day
    content=`<div class="calendar"><div><h2>2026 年 12 月</h2>
      <div class="month">${[...'一二三四五六日'].map(d=>'<small>'+d+'</small>').join('')}<div></div>
      ${Array.from({length:31},(_,i)=>i+1).map(d=>btn('date:'+d,d+(days[d]?'<i>'+days[d]+' 分钟</i>':''),d===day?'chosen':'' )).join('')}</div></div>
      <div><h3>12 月 ${day} 日</h3>${days[day]?img('is3')+'<h3>星际穿越</h3><p>学习了 '+days[day]+' 分钟</p>'+btn('jump:4','继续学习'):'<p>这天没有学习记录。</p>'}</div></div>`
  }
  return '<div class="pad">'+tabsHTML+content+'</div>'
}
function review() {
  const i=state.queue[0]
  if(i===undefined) return emptyBox('circle-check','本轮复习完成','复习片段没有改变正片进度。','go:study','返回学习空间')
  const [t,en,cn,word,meaning]=dialogue[i]
  return `<div class="review"><div class="row"><span>本轮剩余 ${state.queue.length} 个</span><span class="spacer"></span>星际穿越　·　${time(t)}</div>
    <div class="clip">${img('hero')}${ib('clip:'+i,'circle-play','回放原句',50)}</div>
    <h1>${en.replace(word,'<span>'+(state.answer?word:'　　　 ')+'</span>')}</h1>
    <p>${cn}</p>
    ${state.answer?'<p class="accent">'+word+'　'+meaning+'</p><div class="row">'+btn('rating:again','忘了，再来一次')+btn('rating:yes','记得','btn primary')+'</div>':btn('answer','查看答案','btn primary')}
  </div>`
}

function choice(action,label,selected,detail='') {
  return btn(action,'<div class="spacer">'+label+(detail?'<small>'+detail+'</small>':'')+'</div>'+(selected?icon('check',17):''),'choice '+(selected?'selected':''))
}
let clipTimer
function closeModal() {
  clearInterval(clipTimer)
  overlay.close()
  overlay.innerHTML=''
}
function modal(key) {
  const id=state.id
  overlay.className=key
  const titleMap={guide:'映白　·　设计稿目录',filter:'筛选媒体库',sort:'排序方式',versions:'选择片源',menu:title(state.menuId||id),episodeList:'选集'}
  let body=''
  if(key==='missing') {
    const [name,level,reason]=picks[state.missing]
    titleMap.missing=name
    body=img(state.missing)+'<p>'+levels[level]+'　·　'+reason+'</p><p class="muted">已连接的媒体库还没有这部剧。可以换一部，或连接收录了它的 Emby 服务器。</p><div class="row">'+btn('close','继续选片','btn primary')+btn('modal:add','连接 Emby')+'</div>'
  }
  if(key==='clip') {
    const [t,en,cn]=dialogue[state.clip]
    titleMap.clip='星际穿越　·　原句回放'
    body=img('hero')+'<div class="row"><span id="clip-time">'+time(t)+'</span><progress max="5" value="0"></progress>'+ib('clip:'+state.clip,'rotate-ccw','重新回放')+'</div><h3>'+en+'</h3><p class="muted">'+cn+'</p>'
    clearInterval(clipTimer)
    let seconds=0
    clipTimer=setInterval(()=>{
      if(!overlay.open||++seconds>=5) clearInterval(clipTimer)
      if(!overlay.open) return
      overlay.querySelector('progress').value=seconds
      overlay.querySelector('#clip-time').textContent=time(t+seconds)
    },1000)
  }
  if(key==='guide') body=`<p class="muted">按 G 打开目录，Esc 返回。全部为演示数据，播放使用静帧，不连接真实片库。</p>
    <div class="guide-grid">${boards.map(([k,t],i)=>btn('sheet:'+k,'<small>'+String(i+1).padStart(2,'0')+'</small>'+t,'choice')).join('')}</div>`
  if(key==='filter') body=filterOptions.map((opts,i)=>'<small>'+['媒体来源','影片类型','观看状态'][i]+'</small><div class="options">'+
    opts.map((v,j)=>btn('filter:'+i+'-'+j,v,'btn '+(j===state.filters[i]?'active':''))).join('')+'</div>').join('')+
    '<div class="row">'+btn('clear','清空筛选','plain muted')+'<span class="spacer"></span>'+btn('close','查看 '+results().length+' 部作品','btn primary')+'</div>'
  if(key==='sort') body=sorts.map((t,i)=>choice('sort:'+i,t,state.sorting===i)).join('')
  if(key==='versions') body='<p class="muted">'+title(id)+(timeline[id]?'　·　续播位置 '+time(timeline[id]):'')+'</p>'+
    (alternate.includes(id)?[0,1].filter(n=>!n||!state.offline):[source(id)]).map(n=>
      choice('version:'+n,sources[n],source(id)===n,n&&alternate.includes(id)?'1080p　·　5.1 声道　·　MKV':(id==='inter'?'4K HDR　·　7.1 声道　·　蓝光原盘':quality(id)))).join('')
  if(key==='menu') body=choice('detail:'+state.menuId,'查看详情')+choice('bookmark:'+state.menuId,saved.has(state.menuId)?'移出稍后看':'加入稍后看')
  if(key==='episodeList') body=episodes[id][Math.floor(currentEp[id]/10)-1].map(([t],i)=> {
    const ep=Math.floor(currentEp[id]/10)*10+i+1
    return choice('episode:'+ep,'第 '+(i+1)+' 集　'+t,ep===currentEp[id])
  }).join('')
  overlay.innerHTML=['add','failed'].includes(key)?prefDialog(key==='failed'?'fail':''):panelHeading(titleMap[key],'close')+'<div class="dialog-body">'+body+'</div>'
  if(!overlay.open) overlay.showModal()
}
function brandBoard() {
  return `<div class="pad branding">
    <section class="lockup row">${img('brand')}
      <div><h1>映白</h1><p>放映一部电影，记住一句对白。</p></div>
    </section>
    <div class="identity row">
      <div><h2>播放键与对白气泡</h2>
        <p>三角留白指向播放，左下角的折尾让它成为一句对白。</p>
        <p>图标里的杏橙和珊瑚红，分别用在当前操作和播放进度上。</p>
      </div>${btn('go:system','查看界面规范'+icon('arrow-right',16),'btn')}
    </div>
    <div class="identity-sizes">${['深色','浅色'].map((t,i)=>`<section>
      <h3>${t}背景</h3><div class="row">${[96,48,32,16].map(n=>`<div><img src="${art.brand}" alt="映白" style="width:${n}px;height:${n}px">${n} px</div>`).join('')}</div>
    </section>`).join('')}</div>
  </div>`
}
function designSystem() {
  return `<div class="pad specs">
    <div class="row"><h2>界面颜色</h2><span class="spacer"></span>${btn('go:brand','名称与图标'+icon('arrow-right',16),'plain row muted')}</div>
    <div class="palette">${[['#110F14','深色背景'],['#FCF9F6','浅色背景'],['#FFBD76','杏橙 · 高亮'],['#FF6755','珊瑚红 · 进度'],['#FF9A72','深色选中文字'],['#AD381E','浅色选中文字']].map(([c,n])=>'<div><div style="background:'+c+'"></div>'+n+'<p>'+c+'</p></div>').join('')}</div>
    <h2>文字与间距</h2>
    <div class="row type-samples"><h1>媒体库 <small>29</small></h1><h2>继续观看 <small>21</small></h2><div class="card-title">星际穿越 <small>15</small></div><span class="sub">还剩 38 分钟　13</span></div>
    <p>苹方与系统英文字体。1440 宽的窗口两侧各留 47，海报间距 20，圆角 11。缩小时先减少列数。</p>
    <h2>组件与状态</h2>
    <div class="examples"><div>${resumeCard('br')}</div><div><h3>横图直接续播</h3><p>点片名进详情。悬停只给视觉反馈，不请求视频。</p>
    <h3>竖海报先看详情</h3><p>同一作品占一个位置，在播放键旁切换版本。</p>
    <div class="row">${playButton('inter')}${bookmark('inter')}${btn('go:library','查看片库')}</div></div><div>${poster('dune1')}</div></div>
    <p>键盘　⌘ K 搜索　 /　 Tab 移动焦点　 /　 空格播放或暂停　 /　 F 收藏当前句　 /　 Esc 逐层返回</p></div>`
}
function pageContent(p) {
  if(p==='home') return home()
  if(p==='library') return library()
  if(p==='detail') return detail(state.id)
  if(p==='search') return '<div id="results" class="pad">'+searchResults()+'</div>'
  if(p==='later') return '<div class="pad">'+(saved.size?listing([...saved]):emptyBox('bookmark','还没有稍后看的影片','在详情页点书签，想看的电影和剧集就留在这里。','go:library','去媒体库'))+'</div>'
  if(p==='history') {
    const list = watchOrder.filter(id=>timeline[id]>0&&connected(id))
    return '<div class="pad history">'+['今天','昨天'].map((n,i)=>'<h2>'+n+'</h2><div class="strip">'+list.slice(i*4,i?undefined:4).map(resumeCard).join('')+'</div>').join('')+'</div>'
  }
  if(['study','notes','calendar','review','discover'].includes(p)) return studyPage(p)
  if(p==='system') return designSystem()
  if(p==='brand') return brandBoard()
  return preferences(p)
}
const scrollYInPage = () => document.querySelector('main')?.scrollTop || 0
function render(y=scrollYInPage()) {
  const p=state.page
  root.className=state.collapsed?'collapsed':''
  document.body.classList.toggle('light',state.light&&p!=='player')
  root.innerHTML=p==='player'?player():p==='welcome'?preferences(p):sidebar()+'<main>'+toolbar()+pageContent(p)+'</main>'
  const main=document.querySelector('main')
  if(main) main.scrollTop=y
  if(p==='search') document.querySelector('.search-field').focus({preventScroll:true})
  if(p==='player'&&state.learn) document.querySelector('.playing')?.scrollIntoView({block:'center'})
}
function go(p,replace=false) {
  closeModal()
  const from=state.page
  positions[from]=scrollYInPage()
  if(replace||!['detail','player','search','review'].includes(p)) stack.length=0
  else if(p!==from) stack.push({page:from,id:state.id,season:state.season,scroll:positions[from]})
  state.page=p
  render(['detail','player','search','review'].includes(p)?0:positions[p]||0)
}
function back() {
  if(overlay.open) return closeModal()
  if(state.page==='player') {
    if(state.panel) {state.panel='';return render()}
    if(state.lookup) {state.lookup=false;return render()}
    if(state.learn) {state.learn=false;return render()}
    if(!state.fromNote) {
      timeline[state.id]=Math.floor(state.time)
      const old=watchOrder.indexOf(state.id)
      if(old>=0) watchOrder.splice(old,1)
      watchOrder.unshift(state.id)
      state.hero=state.offset=0
    }
  }
  const target=stack.pop()||{page:'home',id:'inter',season:1,scroll:0}
  Object.assign(state,target)
  render(target.scroll)
}
function startPlayer(id,opts={}) {
  closeModal()
  if(!connected(id)) return notify('客厅媒体库暂时离线，请到媒体来源重新连接')
  if(state.page!=='player') stack.push({page:state.page,id:state.id,season:state.season,scroll:scrollYInPage()})
  Object.assign(state,{page:'player',id,paused:!opts.run,fromNote:false,holding:false,panel:'',learn:false,lookup:false,reveal:false,stay:false,time:inProgress(id)?timeline[id]:0},opts)
  render()
}
function seek(t) {
  state.time=Math.max(0,Math.min(t,duration(state.id)))
  if(state.id==='inter') state.line=Math.max(0,dialogue.findLastIndex(d=>d[0]<=state.time))
  state.panel=''
  state.repeated=0
  state.holding=false
  state.lookup=false
  render()
}
function toggle(set,v) {
  if(set.has(v)) set.delete(v)
  else set.add(v)
}
function dispatch(action,arg) {
  const n=Number(arg)
  const s=state
  if(action.startsWith('pref-')) return prefAction(action,arg)
  switch(action) {
    case 'sheet': return loadBoard(arg)
    case 'go': return go(arg)
    case 'close': return closeModal()
    case 'back': return back()
    case 'modal': return modal(arg)
    case 'menu': s.menuId=arg;return modal('menu')
    case 'hero': s.hero=n;break
    case 'slide': s.hero=(s.hero+n+featured().length)%(featured().length||1);break
    case 'shelf': s.offset+=n;break
    case 'collapse': s.collapsed=!s.collapsed;break
    case 'kind': s.kind=n;break
    case 'filter': {
      const [i,j]=arg.split('-').map(Number)
      s.filters[i]=j
      render(0)
      if(overlay.open) modal('filter')
      return
    }
    case 'clear': s.filters=[0,0,0];s.kind=0;closeModal();break
    case 'list': s.list=!s.list;break
    case 'sort': s.sorting=n;closeModal();break
    case 'resetQuery': s.query='';break
    case 'detail':
      if(!connected(arg)) return notify('客厅媒体库暂时离线，请到媒体来源重新连接')
      closeModal()
      stack.push({page:s.page,id:s.id,season:s.season,scroll:scrollYInPage()})
      Object.assign(s,{page:'detail',id:arg,season:Math.floor((currentEp[arg]||10)/10)})
      return render(0)
    case 'bookmark':
      closeModal();toggle(saved,arg);notify(saved.has(arg)?'已加入稍后看':'已移出稍后看');break
    case 'version': versions[s.id]=n;closeModal();notify('已选择'+sources[n]);break
    case 'season': s.season=n+1;break
    case 'episode':
      if(s.page==='player') timeline[s.id]=Math.floor(s.time)
      selectEpisode(s.id,n)
      return startPlayer(s.id,{run:true})
    case 'play': return startPlayer(arg,{run:true})
    case 'restart': return startPlayer(s.id,{time:0,run:true})
    case 'disc': return startPlayer(s.id,{panel:'disc'})
    case 'pause':
      if(s.time===duration(s.id)) {s.paused=false;return seek(0)}
      if(s.holding&&s.learn&&s.line<8) s.line++
      s.holding=false;s.paused=!s.paused;break
    case 'mute': s.muted=!s.muted;break
    case 'full':
      if(document.fullscreenElement) document.exitFullscreen()
      else document.documentElement.requestFullscreen?.().catch(()=>notify('当前预览窗口不支持全屏'))
      return
    case 'stay': s.stay=true;break
    case 'skip': return seek(s.time+n)
    case 'seek': return seek(n)
    case 'speed': s.speed=({1:1.25,1.25:1.5,1.5:2,2:0.75,0.75:1})[s.speed];break
    case 'panel': s.panel=arg;s.lookup=false;break
    case 'track': {
      const [i,j]=arg.split('-').map(Number)
      s.tracks[i]=j
      if(i&&j&&s.tracks[3-i]===3-j) s.tracks[3-i]=0
      break
    }
    case 'level': s.level=n;break
    case 'missing': s.missing=arg;return modal('missing')
    case 'jump': return startPlayer('inter',{learn:true,line:n,fromNote:true,time:dialogue[n][0]})
    case 'learn': s.learn=!s.learn;return seek(s.time)
    case 'line': s.reveal=s.mode===2&&s.line===n&&s.reveal!==n?n:false;s.paused=false;return seek(dialogue[n][0])
    case 'move': s.paused=false;return seek(dialogue[Math.max(0,Math.min(8,s.line+n))][0])
    case 'mode': s.mode=n;s.reveal=false;s.lookup=false;break
    case 'word': s.lookup=!s.lookup;s.paused=true;break
    case 'loop': s.loop=(s.loop+1)%4;s.hold=false;break
    case 'hold': s.hold=!s.hold;s.loop=0;notify(s.hold?'已开启句末暂停':'已关闭句末暂停');break
    case 'saveLine': toggle(lines,n);notify(lines.has(n)?'已收藏到笔记 · 台词':'已移出笔记');break
    case 'saveWord': toggle(words,s.line);notify(words.has(s.line)?'已加入生词本':'已移出生词本');break
    case 'removeWord': words.delete(n);notify('已移出生词本');break
    case 'notes': s.notes=n;break
    case 'date': s.day=n;break
    case 'review': s.queue=[...words];s.answer=false;return go('review')
    case 'answer': s.answer=true;break
    case 'rating': {
      const first=s.queue.shift()
      if(arg==='again') s.queue.push(first)
      s.answer=false;break
    }
    case 'clip': s.clip=n;return modal('clip')
  }
  render()
}
function loadBoard(key) {
  closeModal()
  stack.length=0
  state.page=key
  Object.assign(state,{collapsed:key==='compact',light:key==='light',offline:['empty','offline'].includes(key),
    id:'inter',query:'',level:0,filters:[0,0,0],kind:0,sorting:0,list:false,hero:0,offset:0,season:1,notes:0,line:4,lookup:false,day:26,queue:[...words],answer:key==='answer'})
  if(['detail','series','versions'].includes(key)) {
    state.page='detail'
    if(key==='series') state.id='sev'
  }
  if(['light','filter'].includes(key)) state.page='library'
  if(key==='filter') state.filters=[0,1,0]
  if(['offline','add','failed'].includes(key)) state.page='sources'
  if(key==='missing') Object.assign(state,{page:'discover',missing:'friends',level:0})
  if(key==='clip') Object.assign(state,{page:'notes',clip:7,notes:1})
  if(key==='answer') state.page='review'
  if(key==='series'||key==='next') selectEpisode('sev',13)
  if(key==='compact') state.page='home'
  if(key==='empty'||key==='search') {
    state.page='search'
    state.query=key==='empty'?'太空漫游':'星际'
  }
  if(['player','tracks','chapters','next','learn','word'].includes(key)) {
    const id=key==='next'?'sev':'inter'
    state.page='home'
    return startPlayer(id,{panel:['tracks','chapters'].includes(key)?key:'',learn:['learn','word'].includes(key),lookup:key==='word',
      time:key==='next'?duration(id)-8:2892})
  }
  render(0)
  if(['versions','filter','failed','add','missing','clip'].includes(key)) modal(key)
}
document.addEventListener('click',e=>{
  const target=e.target.closest('[data-a]')
  if(target) dispatch(...target.dataset.a.split(':'))
  else if(e.target===overlay && (e.clientX<overlay.getBoundingClientRect().left||e.clientX>overlay.getBoundingClientRect().right||e.clientY<overlay.getBoundingClientRect().top||e.clientY>overlay.getBoundingClientRect().bottom)) closeModal()
})
document.addEventListener('input',e=>{
  if(e.target.matches('.search-field')) {
    state.query=e.target.value
    document.querySelector('#results').innerHTML=searchResults()
  } else if(e.target.matches('input[type=range]')) {
    state.time=Number(e.target.value)
    e.target.style.setProperty('--pct',state.time*100/duration(state.id)+'%')
    e.target.previousElementSibling.textContent=time(state.time)
  }
})
document.addEventListener('change',e=>{if(e.target.type==='range') seek(Number(e.target.value))})
document.addEventListener('keydown',e=>{
  if(e.isComposing||overlay.open) return
  if(e.key==='Escape'&&(stack.length||['search','detail','review','player','system','brand'].includes(state.page))) {e.preventDefault();return back()}
  if(e.target.matches('input,select')) return
  if(e.key.toLowerCase()==='k'&&(e.metaKey||e.ctrlKey)&&state.page!=='player') {e.preventDefault();go('search')}
  if(e.key.toLowerCase()==='g'&&!e.metaKey&&!e.ctrlKey) modal('guide')
  if(state.page!=='player') return
  if(e.key===' '&&!e.target.matches('button')) {e.preventDefault();dispatch('pause')}
  if(e.key==='ArrowLeft'||e.key==='ArrowRight') dispatch('skip',e.key==='ArrowLeft'?'-10':'10')
  if(e.key.toLowerCase()==='f'&&state.id==='inter'&&!e.metaKey) dispatch('saveLine',state.line)
})
setInterval(()=>{
  if(state.page!=='player'||state.paused||state.panel||overlay.open||document.querySelector('input[type=range]:active')) return
  const total=duration(state.id)
  state.time=Math.min(state.time+state.speed,total)
  if(state.time===total) {
    if(state.autoNext&&!state.stay&&currentEp[state.id]%10<5) return dispatch('episode',currentEp[state.id]+1)
    state.paused=true
    return render()
  }
  if(state.learn&&state.line<8&&state.time>=dialogue[state.line+1][0]) {
    if(state.hold) {state.paused=true;state.holding=true}
    else if(state.loop&&(state.loop===3||(state.repeated||0)<[0,2,4][state.loop])) {
      state.repeated=(state.repeated||0)+1
      state.time=dialogue[state.line][0]
    } else {state.line++;state.repeated=0}
    return render()
  }
  if(total-state.time<=10&&episodes[state.id]) return render()
  const range = document.querySelector('input[type=range]')
  range.value=state.time
  range.style.setProperty('--pct',state.time*100/total+'%')
  range.previousElementSibling.textContent=time(state.time)
},1000)
const initial = new URLSearchParams(location.search).get('sheet')||location.hash.slice(1)
loadBoard(boards.some(([k])=>k===initial)?initial:'home')
