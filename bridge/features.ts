/**
 * Lens features that live on the Mac: "remember this", walkthrough reports,
 * ad shoot logs, meeting notes, and the privacy pause state.
 * Everything is written to a plain folder (default ~/Documents/Lens Notes)
 * so you can open it in Finder.
 */
import { appendFileSync, copyFileSync, existsSync, mkdirSync, readFileSync, writeFileSync } from 'fs'
import { basename, join } from 'path'

const esc = (s: string) => s.replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]!))
const stamp = (d = new Date()) => d.toLocaleString('en-US', { month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit' })
const dayKey = (d = new Date()) => d.toISOString().slice(0, 10)
const safeName = (s: string) => s.replace(/[^\w .-]/g, '').trim().slice(0, 60) || 'Untitled'

type Item = { at: string; note: string; photo?: string }
type Take = { at: string; label: string; verdict: 'keep' | 'redo' | 'maybe'; notes: string; photo?: string }

export class Features {
  privacy = new Map<string, boolean>()   // device id -> paused
  meetingFile?: string
  walkthrough?: { title: string; dir: string; items: Item[] }
  shoot?: { brand: string; script: string; dir: string; takes: Take[] }
  lastFrame = new Map<string, string>()  // device id -> latest frame path
  private lastAuto = -Infinity

  constructor(public notesDir: string, private now: () => number = Date.now) {
    mkdirSync(notesDir, { recursive: true })
  }

  // ── Privacy ──────────────────────────────────────────────────────────────
  setPrivacy(deviceId: string, paused: boolean) {
    this.privacy.set(deviceId, paused)
    if (paused) this.lastFrame.delete(deviceId)
  }
  isPaused(deviceId: string) { return this.privacy.get(deviceId) === true }
  anyPaused() { return [...this.privacy.values()].some(Boolean) }

  noteFrame(deviceId: string, path: string) {
    if (!this.isPaused(deviceId)) this.lastFrame.set(deviceId, path)
  }
  private latestFrame(): string | undefined {
    let best: string | undefined
    for (const [id, p] of this.lastFrame) if (!this.isPaused(id) && existsSync(p)) best = p
    return best
  }
  private keepPhoto(dir: string, prefix: string): string | undefined {
    const src = this.latestFrame()
    if (!src) return undefined
    mkdirSync(dir, { recursive: true })
    const name = `${prefix}-${Date.now()}${src.endsWith('.png') ? '.png' : '.jpg'}`
    copyFileSync(src, join(dir, name))
    return name
  }

  /** Auto frames (ad shoot) reach Claude at most once every 10 seconds. */
  allowAutoFrame(): boolean {
    if (this.now() - this.lastAuto < 10_000) return false
    this.lastAuto = this.now()
    return true
  }

  // ── Remember this ────────────────────────────────────────────────────────
  remember(note: string, withPhoto: boolean) {
    const dir = join(this.notesDir, 'Remembered')
    mkdirSync(dir, { recursive: true })
    const photo = withPhoto ? this.keepPhoto(join(dir, 'photos'), 'memory') : undefined
    const file = join(dir, `${dayKey()}.md`)
    if (!existsSync(file)) writeFileSync(file, `# Remembered ${dayKey()}\n\n`)
    appendFileSync(file, `- **${stamp()}** ${note}${photo ? `\n  ![](photos/${photo})` : ''}\n`)
    return { file, photo }
  }

  // ── Walkthrough reports ──────────────────────────────────────────────────
  walkthroughStart(title: string) {
    const dir = join(this.notesDir, 'Walkthroughs', `${dayKey()} ${safeName(title)}`)
    mkdirSync(join(dir, 'photos'), { recursive: true })
    this.walkthrough = { title: title || 'Walkthrough', dir, items: [] }
    return dir
  }
  walkthroughNote(note: string, withPhoto: boolean) {
    if (!this.walkthrough) this.walkthroughStart('Walkthrough')
    const w = this.walkthrough!
    const photo = withPhoto ? this.keepPhoto(join(w.dir, 'photos'), `spot${w.items.length + 1}`) : undefined
    w.items.push({ at: stamp(), note, photo })
    this.writeWalkthrough()
    return w.items.length
  }
  walkthroughFinish(summary: string) {
    if (!this.walkthrough) return undefined
    const file = this.writeWalkthrough(summary)
    this.walkthrough = undefined
    return file
  }
  private writeWalkthrough(summary = '') {
    const w = this.walkthrough!
    const md = [`# ${w.title}`, `_${stamp()}_`, '', summary ? `## Summary\n${summary}\n` : '', '## Notes',
      ...w.items.map((it, i) => `${i + 1}. **${it.at}** ${it.note}${it.photo ? `\n   ![](photos/${it.photo})` : ''}`)].join('\n')
    writeFileSync(join(w.dir, 'report.md'), md + '\n')
    const html = page(w.title, `
      ${summary ? `<section class="sum"><h2>Summary</h2><p>${esc(summary).replace(/\n/g, '<br>')}</p></section>` : ''}
      ${w.items.map((it, i) => `<article><div class="n">${i + 1}</div><div><p>${esc(it.note)}</p><span>${esc(it.at)}</span>
        ${it.photo ? `<img src="photos/${encodeURIComponent(it.photo)}" alt="">` : ''}</div></article>`).join('')}`)
    const file = join(w.dir, 'report.html')
    writeFileSync(file, html)
    return file
  }

  // ── Ad shoot director ────────────────────────────────────────────────────
  shootStart(brand: string, script: string) {
    const dir = join(this.notesDir, 'Shoots', `${dayKey()} ${safeName(brand)}`)
    mkdirSync(join(dir, 'photos'), { recursive: true })
    this.shoot = { brand: brand || 'Ad', script, dir, takes: [] }
    writeFileSync(join(dir, 'script.md'), `# ${this.shoot.brand} shoot\n\n${script || '(no script given)'}\n`)
    return dir
  }
  shootTake(label: string, verdict: Take['verdict'], notes: string, withPhoto: boolean) {
    if (!this.shoot) this.shootStart('Ad', '')
    const s = this.shoot!
    const photo = withPhoto ? this.keepPhoto(join(s.dir, 'photos'), `take${s.takes.length + 1}`) : undefined
    s.takes.push({ at: stamp(), label: label || `Take ${s.takes.length + 1}`, verdict, notes, photo })
    this.writeShoot()
    return s.takes.length
  }
  shootFinish(summary: string) {
    if (!this.shoot) return undefined
    const file = this.writeShoot(summary)
    const takes = this.shoot.takes
    this.shoot = undefined
    return { file, keep: takes.filter(t => t.verdict === 'keep').map(t => t.label) }
  }
  private writeShoot(summary = '') {
    const s = this.shoot!
    const order = { keep: 0, maybe: 1, redo: 2 } as const
    const sorted = [...s.takes].sort((a, b) => order[a.verdict] - order[b.verdict])
    const md = [`# ${s.brand} shoot — best takes`, `_${stamp()}_`, '', summary ? `${summary}\n` : '',
      '| Take | Verdict | Notes |', '|---|---|---|',
      ...sorted.map(t => `| ${t.label} | ${t.verdict.toUpperCase()} | ${t.notes.replace(/\|/g, '/')} |`)].join('\n')
    writeFileSync(join(s.dir, 'best-takes.md'), md + '\n')
    const html = page(`${s.brand} shoot`, `
      ${summary ? `<section class="sum"><p>${esc(summary)}</p></section>` : ''}
      ${sorted.map(t => `<article class="${t.verdict}"><div class="n">${t.verdict === 'keep' ? '✓' : t.verdict === 'redo' ? '↺' : '?'}</div>
        <div><p><b>${esc(t.label)}</b> ${esc(t.notes)}</p><span>${esc(t.at)}</span>
        ${t.photo ? `<img src="photos/${encodeURIComponent(t.photo)}" alt="">` : ''}</div></article>`).join('')}`)
    const file = join(s.dir, 'best-takes.html')
    writeFileSync(file, html)
    return file
  }

  // ── Meeting notes ────────────────────────────────────────────────────────
  setMeeting(on: boolean) {
    if (on && !this.meetingFile) {
      const dir = join(this.notesDir, 'Meetings')
      mkdirSync(dir, { recursive: true })
      const d = new Date()
      this.meetingFile = join(dir, `${dayKey(d)} ${d.toTimeString().slice(0, 5).replace(':', '')}.md`)
      writeFileSync(this.meetingFile, `# Meeting notes — ${stamp(d)}\n\n_Text only. No audio is kept._\n\n`)
    } else if (!on) {
      this.meetingFile = undefined
    }
  }
  /** Only accepted while meeting notes are on. */
  addTranscript(text: string): boolean {
    if (!this.meetingFile) return false
    appendFileSync(this.meetingFile, `- ${new Date().toTimeString().slice(0, 5)} ${text}\n`)
    return true
  }
  meetingNotes(lastLines = 200) {
    if (!this.meetingFile) return { file: undefined, text: '' }
    const lines = readFileSync(this.meetingFile, 'utf8').split('\n')
    return { file: this.meetingFile, text: lines.slice(-lastLines).join('\n') }
  }

  status() {
    return {
      cameraPaused: this.anyPaused(),
      meetingOn: !!this.meetingFile,
      walkthrough: this.walkthrough ? `${this.walkthrough.title} (${this.walkthrough.items.length} notes)` : null,
      shoot: this.shoot ? `${this.shoot.brand} (${this.shoot.takes.length} takes)` : null,
      notesDir: this.notesDir,
    }
  }
}

function page(title: string, body: string) {
  return `<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>${esc(title)}</title><style>
body{margin:0;background:#0b0b0c;color:#f4f4f5;font:15px/1.5 -apple-system,BlinkMacSystemFont,Inter,system-ui,sans-serif;padding:32px 18px}
main{max-width:760px;margin:0 auto}h1{font-size:28px;letter-spacing:-.02em;margin:0 0 4px}.d{color:#8a8a93;margin-bottom:24px}
article,section.sum{display:flex;gap:14px;background:rgba(255,255,255,.055);border:1px solid rgba(255,255,255,.09);border-radius:18px;padding:16px;margin:12px 0}
section.sum{display:block;border-color:rgba(240,95,42,.5)}h2{font-size:13px;text-transform:uppercase;letter-spacing:.08em;color:#8a8a93;margin:0 0 6px}
.n{min-width:30px;height:30px;border-radius:50%;background:#f05f2a;display:grid;place-items:center;font-weight:600}
article.redo .n{background:#3f3f46}article.maybe .n{background:#71717a}p{margin:0 0 4px}span{color:#8a8a93;font-size:13px}
img{display:block;width:100%;border-radius:12px;margin-top:10px}</style></head><body><main>
<h1>${esc(title)}</h1><div class="d">${esc(stamp())} · Lens</div>${body}</main></body></html>`
}

export { basename }
