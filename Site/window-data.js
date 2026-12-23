// Sample data: the same disk as disk.js, itemised. Sizes are decimal GB in the source and whole MB once loaded,
// so every sum on the page is exact. As in the app, irreplaceable items go to the Trash, simulators and Docker data
// are deleted by their own tools, and everything else is deleted for good.
export const FREE = 182400

const group = (level, title, icon, colour, gb, n, largest, how) => {
  const items = largest.map(([name, folder, size]) => ({
    name, folder, mb: Math.round(size * 1000), n: +(name.match(/([\d,]+) files/)?.[1].replace(',', '') ?? 1)
  }))
  const rest = { rest: true, mb: Math.round(gb * 1000), n }
  for (const item of items) { rest.mb -= item.mb; rest.n -= item.n }
  if (rest.n) items.push(rest)
  const made = { level, title, icon, colour, items, trash: how === 'trash', tool: how === 'tool' }
  for (const item of items) item.group = made
  return made
}
const derived = '~/Library/Developer/Xcode/DerivedData'
const archives = '~/Library/Developer/Xcode/Archives'
const simulators = '~/Library/Developer/CoreSimulator'
const backups = '~/Library/Application Support/MobileSync'

export const groups = [
  group(1, 'Linked worktrees', 'branch', 'agent', 18.2, 34, [['checkout-flow in storefront', '~/Developer/storefront-checkout-flow', 3.1], ['new-parser in compiler', '~/Developer/compiler-new-parser', 2.6], ['ios-widgets in app', '~/Developer/app-ios-widgets', 1.9]]),
  group(1, 'Abandoned agent worktrees', 'branch', 'agent', 11.1, 21, [['billing-ui in storefront', '~/.claude/worktrees/billing-ui', 4.8], ['e2e-tests in storefront', '~/.cursor/worktrees/e2e-tests', 3.3], ['retry-queue in api', '~/.codex/worktrees/retry-queue', .9]]),
  group(1, 'Xcode DerivedData', 'box', 'xcode', 9.6, 12, [['Storefront-hbxq', derived, 4.2], ['Notes-dkwz', derived, 2.4], ['Player-ayte', derived, 1.1]]),
  group(1, 'Landed agent worktrees', 'branch', 'agent', 2.8, 9, [['fix-auth in api', '~/.codex/worktrees/fix-auth', .8], ['search-index in api', '~/.codex/worktrees/search-index', .6], ['dark-icons in app', '~/.claude/worktrees/dark-icons', .4]]),
  group(1, 'Download caches', 'down', 'cache', 2.6, 7, [['_cacache', '~/.npm', 1.2], ['uv', '~/.cache', .7], ['Homebrew', '~/Library/Caches', .4]]),
  group(1, 'npx installs', 'shell', 'cache', 1.9, 13, [['4f1c02a9', '~/.npm/_npx', .5], ['b83e77d1', '~/.npm/_npx', .3], ['19ad5c60', '~/.npm/_npx', .3]]),
  group(1, 'Logs', 'page', 'cache', .9, 40, [['codex-tui.log', '~/.codex/log', .4], ['claude-cli-nodejs', '~/Library/Caches', .2], ['vite.log', '~/Library/Logs', .1]]),
  group(2, 'Installed toolchains', 'box', 'xcode', 15.1, 23, [['swift-6.0-RELEASE', '~/Library/Developer/Toolchains', 3.7], ['nightly-aarch64', '~/.rustup/toolchains', 1.8], ['v18.20.4', '~/.nvm/versions/node', .4]]),
  group(2, 'Simulators', 'phone', 'virtual', 6.4, 8, [['iPhone 15 Pro, iOS 17.5', simulators, 2.1], ['iPad Air, iOS 17.5', simulators, 1.6], ['iPhone SE, iOS 16.4', simulators, .9]], 'tool'),
  group(2, 'Docker images', 'box', 'virtual', 4.2, 16, [['Build cache', 'Docker', 1.9], ['node:20', 'Docker', 1.1], ['postgres:15', 'Docker', .4]], 'tool'),
  group(2, 'Old screenshots', 'camera', 'media', 3.5, 3895, [['storefront · 1,204 files', '~/Pictures/Screenshots/storefront', 1.3], ['api · 980 files', '~/Pictures/Screenshots/api', .8], ['app · 611 files', '~/Pictures/Screenshots/app', .6]], 'trash'),
  group(2, 'Old Xcode archives', 'phone', 'xcode', 2.3, 5, [['Storefront 2.4', archives, .8], ['Storefront 2.3', archives, .7], ['Notes 1.1', archives, .4]], 'trash'),
  group(3, 'Music, movies and downloads', 'film', 'media', 69.2, 1638, [['Movies · 12 files', '~/Movies', 31.4], ['Downloads · 206 files', '~/Downloads', 19], ['Samples · 1,420 files', '~/Music/Samples', 18.8]], 'trash'),
  group(3, 'Virtual machine disks', 'gears', 'virtual', 27, 2, [['ubuntu.qcow2', '~/VMs', 16.5], ['windows-11.vmdk', '~/VMs', 10.5]], 'trash'),
  group(3, 'Agent context folders', 'spark', 'agent', 22.4, 131, [['.context in storefront', '~/Developer/storefront/.context', 6.2], ['.context in api', '~/Developer/api/.context', 4.1], ['.context in compiler', '~/Developer/compiler/.context', 2.7]], 'trash'),
  group(3, 'Local AI models', 'box', 'model', 18.6, 2, [['coder-32b.gguf', '~/models', 13.9], ['embed-large.gguf', '~/models', 4.7]], 'trash'),
  group(3, 'Old device backups', 'gears', 'app', 12.1, 2, [['iPhone', backups, 8.7], ['iPad', backups, 3.4]], 'trash'),
  group(3, 'Large apps', 'app', 'app', 9.8, 6, [['Old game', '/Applications', 4.6], ['Video editor', '/Applications', 2.8], ['CAD viewer', '/Applications', 1.1]], 'trash')
]

// Words from NukeDial.swift and CleanupPanel.swift.
const mixed = 'Simulators, Docker data and what you can rebuild or download again are deleted. Everything else goes to the Trash.'
export const levels = {
  1: { name: 'Sweep', title: 'Clear builds and clutter', about: 'Caches, logs, build output and agent worktrees. Anything that can’t rebuild itself goes to the Trash.' },
  2: { name: 'Deep', title: 'Clear developer tools', about: 'Also simulators, Docker, old Xcode, archives, old sessions and screenshots.' },
  3: { name: 'MOAB', title: 'Clear everything', about: 'Also music, movies, downloads, apps, models, VMs, agent context and backups.' }
}
export function hint(tools, deleting) {
  if (tools) return deleting ? mixed : 'Simulators and Docker data are deleted. Everything else goes to the Trash.'
  if (deleting) return 'What you can rebuild or download again is deleted for good. Everything else goes to the Trash.'
  return 'Everything goes to the Trash. Put it back from History.'
}
