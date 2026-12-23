// The app's Cleanup window, working on sample data. Layout, words and behaviour follow Sources/MUTX: NukeDial,
// CleanupPanel, CleanupRunView and the History page in TidyView.
import { FREE, groups, levels, hint } from './window-data.js'
import { drawVortex } from './vortex.js'
import { createLight } from './light.js'
import { createCubes } from './window-cubes.js'

const still = matchMedia('(prefers-reduced-motion: reduce)')
const clamp = (x, low = 0, high = 1) => Math.min(high, Math.max(low, x))
const wait = ms => new Promise(done => setTimeout(done, ms))
const number = n => n.toLocaleString('en-US')
const count = n => number(n) + (n === 1 ? ' item' : ' items')
const sum = (list, key) => list.reduce((total, x) => total + x[key], 0)
// Readout.size in ReportStyle.swift.
function size(mb) {
  const [value, unit] = mb < 1 ? [0, 'B'] : mb < 1000 ? [mb, 'MB'] : [mb / 1000, 'GB']
  return +value.toFixed(value >= 100 ? 1 : 2) + ' ' + unit
}
const readout = mb => { const [value, unit] = size(mb).split(' '); return `${value} <small>${unit}</small>` }
const icon = (id, name = '') => `<svg aria-hidden="true"${name && ` class="${name}"`}><use href="#mac-${id}"/></svg>`
const glyph = level => `<span class="glyph" aria-hidden="true">${'<i></i>'.repeat(level)}</span>`

// The next frame, or soon after when a hidden tab gets none.
const frame = () => new Promise(done => { const late = setTimeout(done, 250); requestAnimationFrame(() => { clearTimeout(late); done() }) })
async function tween(ms, draw) {
  const start = performance.now()
  for (let t = still.matches ? 1 : 0; t < 1; t = clamp((performance.now() - start) / ms)) { draw(t); await frame() }
  draw(1)
}
function animate(element, frames, options) {
  if (!still.matches) element.animate(frames, { duration: 260, easing: 'cubic-bezier(.2,.8,.2,1)', fill: 'backwards', ...options })
}

export function start(mac) {
  const $ = (selector, root = mac) => root.querySelector(selector)
  const $$ = (selector, root = mac) => [...root.querySelectorAll(selector)]
  const section = mac.parentElement
  const dial = $('.dial'), controls = $('.controls'), job = $('.job'), list = $('.list'), fire = $('.fire'), page = $('.page')
  const tell = text => { $('.status').textContent = text }

  let level = 1
  let free = FREE
  let open = null
  let busy = false
  let runs = []
  const off = new Set(), gone = new Set()   // items: left out of the plan, and cleared

  /* The plan: what each level finds, less what was cleared. */
  const present = group => group.items.filter(item => !gone.has(item))
  const found = () => groups.filter(g => g.level <= level && present(g).length)
    .map(g => ({ group: g, mb: sum(present(g), 'mb') })).sort((a, b) => b.mb - a.mb).map(x => x.group)
  const chosen = group => present(group).filter(item => !off.has(item))

  /* The dial */
  const vortex = $('.vortex')
  let power = 1, turning = 0
  drawVortex(vortex, power)
  $('.art img')?.remove()
  function turn() {
    const mine = ++turning, from = power
    if (from !== level) tween(540, t => {
      if (mine === turning) drawVortex(vortex, power = from + (level - from) * t * t * (3 - 2 * t))
    })
  }
  const state = name => { dial.dataset.state = name; if (name === 'run' || name === 'plan') drawVortex(vortex, power, name === 'plan') }

  let shown = 0, counting = 0
  function read(mb, n) {
    const mine = ++counting, from = shown
    $('.reading span').textContent = count(n)
    tween(from === mb ? 0 : 320, t => {
      if (mine !== counting) return
      shown = t < 1 ? Math.round((from + (mb - from) * (1 - (1 - t) ** 3)) / 100) * 100 : mb
      $('.reading strong').innerHTML = readout(shown)
    })
  }
  const showFree = mb => { const text = size(mb) + ' free'; if ($('.space').textContent !== text) $('.space').textContent = text }

  function plan() {
    const all = found(), items = all.flatMap(chosen)
    const mb = sum(items, 'mb'), n = sum(items, 'n')
    dial.dataset.level = level
    $('h3', controls).textContent = levels[level].title
    $('.about', controls).textContent = levels[level].about
    $('.hint', controls).textContent = all.length
      ? hint(items.some(i => i.group.tool), items.some(i => !i.group.tool && !i.group.trash)) : 'Nothing to clear.'
    fire.innerHTML = all.length ? icon('bolt') + `<span>${n ? 'Nuke ' + size(mb) : 'Nothing selected'}</span>` : icon('reset') + '<span>Scan again</span>'
    fire.disabled = all.length > 0 && !n
    if (all.length) read(mb, n)
    else { counting++; shown = 0; $('.reading strong').innerHTML = icon('tick'); $('.reading span').textContent = 'All clear' }
    turn()
  }

  /* Category rows */
  function row(group) {
    const el = document.createElement('div')
    el.className = 'group'
    el.innerHTML = `<div class="row"><label class="switch"><input class="sr" type="checkbox" role="switch" aria-label="Include ${group.title}"><i></i></label><button type="button" class="open" aria-expanded="false">${icon(group.icon)}<span>${group.title}</span><small></small><b>${size(sum(present(group), 'mb'))}</b>${icon('right', 'chevron')}</button></div>`
    const update = () => {
      const all = present(group), on = chosen(group), n = sum(on, 'n')
      el.classList.toggle('off', !n)
      $('.switch input', el).checked = n > 0
      $('small', el).textContent = n === sum(all, 'n') ? count(n) : `${number(n)} of ${number(sum(all, 'n'))}`
      $$('.item input', el).forEach((box, i) => { box.checked = !off.has(all[i]) })
    }
    const include = (item, on) => on ? off.delete(item) : off.add(item)
    $('.switch input', el).addEventListener('change', event => {
      present(group).forEach(item => include(item, event.target.checked))
      update(); plan()
    })
    $('.open', el).addEventListener('click', () => {
      const show = open !== group
      open = show ? group : null
      $$('.items').forEach(items => { $('.open', items.parentElement).setAttribute('aria-expanded', false); items.remove() })
      if (!show) return
      const items = document.createElement('div')
      items.className = 'items'
      const all = present(group)
      items.innerHTML = all.map(item => item.rest
        ? `<p>${number(item.n)} smaller ${item.n === 1 ? 'item follows' : 'items follow'} the category switch.</p>`
        : `<label class="item"><input type="checkbox"><span>${item.name}<small>${item.folder}</small></span><b>${size(item.mb)}</b></label>`).join('')
      $$('input', items).forEach((box, i) => box.addEventListener('change', () => { include(all[i], box.checked); update(); plan() }))
      $('.open', el).setAttribute('aria-expanded', true)
      el.append(items)
      update()
      animate(items, [{ opacity: 0, transform: 'translateY(-8px)' }, { opacity: 1, transform: 'none' }], { duration: 200 })
    })
    update()
    return el
  }
  function rows() {
    open = null
    const all = found()
    list.replaceChildren(...all.map(row))
    if (all.length || level === 3) return
    const next = level + 1
    list.innerHTML = `<div class="next">${glyph(next)}<span>${levels[next].about}</span><button type="button" class="link">Try ${levels[next].name}</button></div>`
    $('.link', list).addEventListener('click', () => $(`.levels [value="${next}"]`).click())
  }
  function showPlan() {
    job.hidden = true
    controls.hidden = false
    state('plan')
    plan()
    rows()
  }
  $('.levels').addEventListener('change', event => {
    level = +event.target.value
    plan()
    rows()
    list.childNodes.forEach((el, i) => i < 9 && animate(el, [{ opacity: 0, transform: 'translateY(8px)' }, { opacity: 1, transform: 'none' }], { delay: i * 18 }))
    tell(`${levels[level].name}. ${size(sum(found().flatMap(chosen), 'mb'))} selected.`)
  })

  /* A scan. The sample Mac fills up again. */
  const rescan = $('[data-do=scan]'), history = $('[data-do=history]')
  const working = on => { busy = rescan.disabled = history.disabled = on }
  async function scan() {
    if (busy) return
    working(true)
    show(false)
    const run = runs.length
    free = FREE
    gone.clear()
    off.clear()
    runs = []
    if (run) cubes?.clear()
    job.hidden = fire.hidden = true
    controls.hidden = false
    state('scan')
    $('.art .reading span').textContent = 'Scanning'
    const line = $('.scanline')
    line.hidden = false
    list.style.minHeight = list.offsetHeight + 'px'
    list.replaceChildren()
    counting++
    await tween(1500, t => {
      const done = Math.floor((1 - (1 - t) ** 1.6) * groups.length)
      $('.reading strong').innerHTML = Math.floor(done / groups.length * 100) + '%'
      $('.ring circle').style.strokeDashoffset = 100 - done / groups.length * 100
      $('i', line).style.transform = `scaleX(${done / groups.length})`
      $('span', line).textContent = groups[Math.min(done, groups.length - 1)].title
      $('.hint', controls).textContent = `${done} of ${groups.length} areas scanned`
    })
    line.hidden = true
    fire.hidden = false
    list.style.minHeight = ''
    working(false)
    shown = 0
    showFree(free)
    showPlan()
  }
  rescan.addEventListener('click', scan)

  /* The confirmation. Sweep needs none. */
  const alert = $('.alert')
  let answer
  function ask(items) {
    const n = sum(items, 'n')
    const mb = sum(items, 'mb')
    const personal = sum(items.filter(i => ['Music, movies and downloads', 'Large apps'].includes(i.group.title)), 'mb')
    const tools = sum(items.filter(i => i.group.tool), 'n')
    const deleting = sum(items.filter(i => !i.group.tool && !i.group.trash), 'n')
    const lines = ['Anything in use or changed since the scan stays put.']
    if (personal) lines.push(`This includes ${size(personal)} of your music, movies, downloads and apps.`)
    if (deleting) lines.push(`${count(deleting)} you can rebuild, download or check out again ${deleting === 1 ? 'is' : 'are'} deleted for good.`)
    if (tools) lines.push(`${count(tools)}, such as simulators and Docker data, can’t be put back.`)
    lines.push(tools + deleting ? 'Everything else can, from History.' : 'Put things back from History.')
    $('h3', alert).textContent = `Nuke ${size(mb)}?`
    $('p', alert).textContent = lines.join(' ')
    $('.yes', alert).textContent = `Nuke ${number(n)} items`
    alert.hidden = false
    $('.bar').inert = $('.body').inert = true
    animate(alert.firstElementChild, [{ opacity: 0, transform: 'scale(.94)' }, { opacity: 1, transform: 'none' }], { duration: 200 })
    $('.no', alert).focus({ preventScroll: true })
    return new Promise(done => { answer = done })
  }
  function close(yes) {
    alert.hidden = true
    $('.bar').inert = $('.body').inert = false
    answer(yes)
  }
  $('.yes', alert).addEventListener('click', () => close(true))
  $('.no', alert).addEventListener('click', () => close(false))
  alert.addEventListener('keydown', event => { if (event.key === 'Escape') close(false) })

  fire.addEventListener('click', async () => {
    if (busy) return
    const picked = found().filter(g => chosen(g).length)
    if (!picked.length) return scan()
    if (level > 1 && !await ask(picked.flatMap(chosen))) return fire.focus({ preventScroll: true })
    nuke(picked)
  })

  /* A run: rows feed into the dial, each gigabyte leaves as a cube, and the shock carries off what is gone for good. */
  let light = null, cubes = null
  const which = () => `<p class="which">${glyph(level)}${levels[level].name}</p>`
  async function nuke(picked) {
    working(true)
    const work = picked.map(group => ({ group, items: chosen(group) }))
    const total = sum(work.flatMap(w => w.items), 'n')
    const run = { level, date: new Date(), work: [], state: '' }
    let stopping = false
    controls.hidden = true
    job.hidden = false
    job.innerHTML = `${which()}<h3>Checking your files</h3><p class="note">MUTX rechecks each item and skips anything that’s changed or in use.</p><div class="moving"><i class="spinner"></i><span>Verifying files…</span><button type="button" class="stop">Stop</button></div>`
    const stop = $('.stop', job)
    stop.addEventListener('click', () => {
      stopping = stop.disabled = true
      stop.textContent = 'Stopping…'
      $('h3', job).textContent = 'Stopping cleanup'
      $('.note', job).textContent = 'Finishing the current item. Everything else stays in place.'
    })
    stop.focus({ preventScroll: true })
    state('run')
    const glow = !still.matches && light?.ready() ? light.play(level) : null
    if (glow) state('glow')

    // Rows that were left out stay out of the way. The rest slide under the dial, one after another.
    open = null
    $$('.items').forEach(items => items.remove())
    $$('.group.off').forEach(el => el.remove())
    $('.body').scrollTop = 0
    const height = list.firstElementChild.offsetHeight
    list.style.minHeight = list.offsetHeight + 'px'
    const step = [0, 190, 150, 140][level]
    if (!still.matches) await wait(320)
    if (!stopping) {
      $('h3', job).textContent = 'Cleaning up'
      $('.spinner', job).className = 'progress'
      const from = free, began = performance.now()
      let cubed = 0
      // `at` counts rows that have gone in. Stop lets the current one finish.
      for (let at = 0; ; await frame()) {
        const end = () => stopping ? run.work.length : work.length
        at = still.matches ? end() : Math.min((performance.now() - began) / step, end())
        while (!stopping && run.work.length < work.length && run.work.length <= at) {
          const next = work[run.work.length]
          run.work.push(next)
          const reached = Math.round(sum(run.work.flatMap(w => w.items), 'mb') / 1000)
          if (!still.matches) cubes?.launch(reached - cubed, next.group.colour, next.group.trash, run, step / 1000)
          cubed = reached
        }
        const past = run.work.slice(0, -1).flatMap(w => w.items), now = run.work.at(-1)
        const part = clamp(at - run.work.length + 1)
        const cleared = Math.round(sum(past, 'n') + sum(now.items, 'n') * part)
        const back = sum(past.filter(i => !i.group.trash), 'mb') + (now.group.trash ? 0 : sum(now.items, 'mb') * part)
        list.style.transform = `translateY(${-at * height}px)`
        $('.progress', job).style.setProperty('--v', cleared / total)
        $('.moving span', job).textContent = `${number(cleared)} of ${number(total)}`
        showFree(Math.round((from + back) / 100) * 100)
        if (at >= end()) break
      }
    }

    const items = run.work.flatMap(w => w.items)
    run.items = items
    run.n = sum(items, 'n')
    run.mb = sum(items, 'mb')
    run.trash = items.filter(i => i.group.trash)
    run.inTrash = sum(run.trash, 'mb')
    run.deleted = run.mb - run.inTrash
    run.state = run.trash.length ? 'trash' : 'deleted'
    run.left = work.slice(run.work.length).flatMap(w => w.items)
    free += run.deleted
    showFree(free)
    items.forEach(item => gone.add(item))
    if (items.length) runs.unshift(run)
    result(run)
    if (glow) {
      const length = glow.finish()
      cubes?.blast(run, length / 1000 * .1)
      await wait(length * .62)
    } else cubes?.blast(run, 0)
    state(items.length ? 'done' : 'none')
    working(false)
  }

  /* The result and its receipt */
  function result(run) {
    const { n, deleted, inTrash, left } = run
    const kept = left.length ? ` · ${number(sum(left, 'n'))} left in place` : ''
    const title = !n ? 'Nothing moved' : deleted ? size(deleted) + ' freed' : size(inTrash) + ' in Trash'
    const binned = sum(run.trash, 'n')
    const note = !n ? 'Your files are still in place.'
      : !inTrash ? 'Gone for good. You can rebuild, download or check these out again.'
        : deleted ? `${size(inTrash)} more is in Trash. Empty it to get that back now, or Undo to put it back.`
          : 'Empty it to get the space back now, or Undo to put everything back.'
    job.innerHTML = `${which()}<h3>${title}</h3>${n ? `<p class="cleared">${count(n)} cleared${deleted && inTrash ? ` · ${number(binned)} in Trash` : ''}${kept}</p>` : ''}<p class="note">${note}</p>
      <div class="acts">${inTrash ? `<button type="button" class="primary bin">Empty Trash</button><button type="button" class="plain done">Done</button><button type="button" class="plain back-up">${icon('undo')}Undo</button>` : '<button type="button" class="primary done">Done</button>'}</div>`
    $('.done', job).addEventListener('click', finish)
    $('.bin', job)?.addEventListener('click', () => settle(run, true))
    $('.back-up', job)?.addEventListener('click', () => settle(run, false))
    ;($('.bin', job) || $('.done', job)).focus({ preventScroll: true })
    animate($('h3', job), [{ opacity: 0, transform: 'translateY(10px)' }, { opacity: 1, transform: 'none' }], { duration: 420 })
    receipt(run)
    tell(title + '.')
  }
  function finish() { if (!busy) { showPlan(); fire.focus({ preventScroll: true }) } }

  const path = ({ name, folder }) => {
    const leaf = name.split(' · ')[0].split(' in ')[0]
    return folder.endsWith(leaf) ? folder : folder + '/' + leaf
  }
  function receipt(run) {
    const from = run.left.length ? run.left : run.items
    const lines = from.filter(item => !item.rest).sort((a, b) => b.mb - a.mb).slice(0, 4)
    const more = sum(from, 'n') - lines.length
    list.style.transform = list.style.minHeight = ''
    list.innerHTML = `<div class="receipt"><h4>${run.left.length ? 'What stayed in place' : 'Cleaned up'}</h4><ul>${lines.map(item => run.left.length
      ? `<li class="kept"><span>${path(item)}<small>Stopped before this item.</small></span></li>`
      : `<li>${icon('tick')}<span>${path(item)}</span><b>${size(item.mb)}</b></li>`).join('')}</ul>${more > 0 && !run.left.length ? `<p>And ${number(more)} more in History</p>` : ''}</div>`
    $$('li', list).forEach((el, i) => animate(el, [{ opacity: 0, transform: 'translateY(10px)' }, { opacity: 1, transform: 'none' }], { duration: 300, delay: i * 45 }))
  }

  // Empty Trash frees what this cleanup moved. Undo puts it back where it was.
  function settle(run, empty) {
    if (busy || run.state !== 'trash') return
    run.state = empty ? 'emptied' : 'restored'
    cubes?.settle(run, empty)
    if (empty) {
      const from = free
      free += run.inTrash
      tween(700, t => { if (!busy) showFree(t < 1 ? Math.round((from + run.inTrash * t) / 100) * 100 : free) })
    } else run.trash.forEach(item => gone.delete(item))
    if (runs[0] === run && !job.hidden) {
      const title = empty ? size(run.mb) + ' freed' : run.deleted ? size(run.deleted) + ' freed' : 'All put back'
      $('h3', job).textContent = title
      $('.cleared', job).textContent = empty ? count(run.n) + ' cleared' : `${count(sum(run.trash, 'n'))} put back`
      $('.note', job).textContent = empty ? 'Gone for good. Shared files may free a little less.' : 'Everything that was in Trash is back in place.'
      $('.acts', job).innerHTML = '<button type="button" class="primary done">Done</button>'
      $('.done', job).addEventListener('click', finish)
      if (page.hidden) $('.done', job).focus({ preventScroll: true })
      tell(title + '.')
    } else if (job.hidden) showPlan()
    if (!page.hidden) past()
  }

  /* History */
  function past() {
    const kept = run => run.mb - (run.state === 'restored' ? run.inTrash : 0)
    const outcome = run => [
      run.deleted && `${number(run.n - sum(run.trash, 'n'))} deleted for good`,
      run.inTrash && number(sum(run.trash, 'n')) + { trash: ' in Trash', emptied: ' permanently deleted', restored: ' put back' }[run.state],
      run.left.length && `${number(sum(run.left, 'n'))} skipped`
    ].filter(Boolean).join(' · ')
    page.innerHTML = '<h3>History</h3>' + (runs.length
      ? `<p class="estimate"><b>${size(runs.reduce((all, run) => all + kept(run), 0))}</b>Cleanup estimate · 7 days · ${runs.length} ${runs.length === 1 ? 'run' : 'runs'}</p><h4>Cleanup history</h4>` + runs.map(run => `<div class="past"><div>${run.date.toLocaleString('en-US', { month: 'short', day: 'numeric', year: 'numeric', hour: 'numeric', minute: '2-digit' }).replace(/, (?=\d+:)/, ' at ')} · By you<small>${outcome(run)}</small></div>${run.state === 'trash' ? '<button type="button" class="small">Put Back All</button>' : ''}<b>${size(kept(run))}<small>Cleanup estimate</small></b></div>`).join('')
      : `<div class="none">${icon('history')}<h4>No cleanups in the last 7 days</h4><p>Your reports and recovery options will appear here.</p></div>`)
    const waiting = runs.filter(run => run.state === 'trash')
    $$('.small', page).forEach((button, i) => button.addEventListener('click', () => settle(waiting[i], false)))
  }
  function show(on) {
    page.hidden = !on
    $('.cleanup').hidden = on
    $('.home').hidden = !on
    history.setAttribute('aria-pressed', on)
    if (on) past()
    $('.body').scrollTop = 0
  }
  history.addEventListener('click', () => show(page.hidden))
  $('.home').addEventListener('click', () => show(false))

  showFree(free)
  shown = sum(found().flatMap(chosen), 'mb')
  $('.levels [value="1"]').checked = true
  showPlan()
  mac.inert = false

  cubes = createCubes($('.burst', section), () => {
    const box = section.getBoundingClientRect()
    const inside = el => { const r = el.getBoundingClientRect(); return { left: r.left - box.left, right: r.right - box.left, top: r.top - box.top, bottom: r.bottom - box.top } }
    const words = document.createRange()
    words.selectNodeContents($('h2', section))
    const win = inside(mac), art = inside($('.art'))
    win.width = mac.offsetWidth
    // A phone shows the top of a long window, so the cubes stay there.
    return { width: section.clientWidth, height: Math.min(section.clientHeight, win.top + 1100), title: inside(words), window: win, middle: [section.clientWidth / 2, (art.top + art.bottom) / 2] }
  })
  // The effects are compiled while the window is still off the screen, the cubes at the first touch. Both give their
  // WebGL contexts back once the window is well out of view.
  light = createLight($('.light'))
  new IntersectionObserver(([entry]) => {
    if (entry.isIntersecting) { light.ready(); cubes.show() } else if (!busy) { light.rest(); cubes.rest() }
  }, { rootMargin: '30% 0px' }).observe(section)
  for (const event of ['pointerenter', 'pointerdown', 'focusin']) mac.addEventListener(event, () => { if (!still.matches) cubes.warm() }, { passive: true })
  let width = innerWidth
  new ResizeObserver(() => { if (width !== innerWidth) { width = innerWidth; cubes?.resize() } }).observe(section)
}
