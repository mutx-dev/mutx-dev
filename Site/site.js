const install = document.querySelector('.install')
const copy = install.querySelector('button')
if (navigator.clipboard) {
  copy.hidden = false
  let timer
  copy.addEventListener('click', async () => {
    const command = document.querySelector('#brew')
    const status = install.querySelector('[role=status]')
    clearTimeout(timer)
    try {
      await navigator.clipboard.writeText(command.textContent)
      copy.classList.add('done')
      status.textContent = 'Copied'
    } catch {
      const selection = window.getSelection()
      selection.selectAllChildren(command)
      status.textContent = 'Command selected. Use Copy to continue.'
    }
    timer = setTimeout(() => {
      copy.classList.remove('done')
      status.textContent = ''
    }, 2000)
  })
}

function revealAnswer() {
  const section = document.getElementById(location.hash.slice(1))
  if (section instanceof HTMLDetailsElement) section.open = true
}
window.addEventListener('hashchange', revealAnswer)
revealAnswer()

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
