const mixer = document.querySelector('.mixer')
const vocal = document.querySelector('#vocal')
const master = document.querySelector('#master')
function updateMix() {
  const voice = vocal.checked ? 6 : 2
  const output = master.checked ? 4 : 1
  const peak = -8 + voice + output
  const failing = peak > 0
  vocal.previousElementSibling.textContent = '+' + voice + ' dB'
  master.previousElementSibling.textContent = '+' + output + ' dB'
  document.querySelector('#peak').textContent = (failing ? '+' : '−') + Math.abs(peak) + ' dB'
  document.querySelector('#verdict').textContent = failing ? 'Fail' : 'Pass'
  document.querySelector('#reason').textContent = Math.abs(peak) + ' dB ' + (failing ? 'above' : 'below') + ' the ceiling'
  mixer.classList.toggle('pass', !failing)
  document.querySelector('#level').style.setProperty('--empty', (4 - peak) * 100 / 12 + '%')
}
mixer.addEventListener('change', updateMix)
updateMix()

const shots = {
  diagnosis: ['The merge is clean. Two changes fail the test together.', document.querySelector('#scene').alt],
  compare: ['Review the two edits that pushed the mix over its limit.', 'Side-by-side diffs show the vocal gain changing from 2 to 6 dB and the master gain changing from 1 to 4 dB.'],
  conflict: ['Git found a conflict. Checks stop until you change the selection.', 'The soft-voice branch edits the same line as the vocals branch. MUTX shows the Git conflict and disables Run check.']
}
const frame = document.querySelector('.window')
const image = document.querySelector('#scene')
const controls = document.querySelectorAll('.views button')
const indicator = document.querySelector('.range i')
function updatePosition() {
  indicator.style.width = 100 * frame.clientWidth / frame.scrollWidth + '%'
  indicator.style.transform = 'translateX(' + 100 * frame.scrollLeft / frame.clientWidth + '%)'
}
frame.addEventListener('scroll', updatePosition, { passive: true })
function frameShot(view) {
  const crop = view === 'compare' ? 0.39 : 0.213
  frame.scrollLeft = frame.scrollWidth * crop
  updatePosition()
}
controls.forEach(button => button.addEventListener('click', () => {
  const view = button.dataset.view
  const [caption, alt] = shots[view]
  image.src = '/' + view + '.webp'
  image.alt = alt
  document.querySelector('#caption').textContent = caption
  document.querySelector('#zoom').href = image.src
  controls.forEach(item => item.setAttribute('aria-pressed', String(item === button)))
  frameShot(view)
}))
new ResizeObserver(() => frameShot(document.querySelector('.views [aria-pressed=true]').dataset.view)).observe(frame)
function revealAnswer() {
  if (location.hash === '#privacy') document.querySelector('#privacy').open = true
}
document.querySelector('a[href="#privacy"]').addEventListener('click', () => {
  document.querySelector('#privacy').open = true
})
window.addEventListener('hashchange', revealAnswer)
revealAnswer()

// The same three families of curves as the native welcome screen.
const art = document.querySelector('.weave')
const svg = 'http://www.w3.org/2000/svg'
for (const [layer, color] of ['#9f9481', '#ff4d00', '#f89748'].entries()) {
  for (let i = 0; i < 32; i++) {
    const t = i / 31
    const path = document.createElementNS(svg, 'path')
    const y = 116 + 145 * layer + t * 141
    const end = 315 + 131 * layer - t * 202
    path.setAttribute('stroke', color)
    path.setAttribute('stroke-width', layer === 0 ? '1' : '1.65')
    path.setAttribute('d', 'M-30 ' + y + ' C 310 ' + y + ' 180 ' + (554 - 450 * t) + ' 757 400 S 1240 ' + (end + 124) + ' 1590 ' + end)
    art.append(path)
  }
}
