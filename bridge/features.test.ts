import { expect, test } from 'bun:test'
import { existsSync, mkdtempSync, readFileSync, writeFileSync } from 'fs'
import { tmpdir } from 'os'
import { join } from 'path'
import { Features } from './features'

const jpeg = Buffer.from([0xff, 0xd8, 0xff, 0xe0, 1, 2, 3])
function setup() {
  const dir = mkdtempSync(join(tmpdir(), 'lens-notes-'))
  const frame = join(dir, 'frame.jpg')
  writeFileSync(frame, jpeg)
  let t = 0
  const f = new Features(join(dir, 'Lens Notes'), () => t)
  return { f, frame, advance: (ms: number) => { t += ms } }
}

test('remember saves note and photo', () => {
  const { f, frame } = setup()
  f.noteFrame('d1', frame)
  const r = f.remember('Whiteboard: Q1 goals', true)
  expect(readFileSync(r.file, 'utf8')).toContain('Whiteboard: Q1 goals')
  expect(r.photo).toBeTruthy()
})

test('privacy pause: no photo is kept, even if a frame was seen before', () => {
  const { f, frame } = setup()
  f.noteFrame('d1', frame)
  f.setPrivacy('d1', true)
  f.noteFrame('d1', frame)
  expect(f.remember('secret meeting', true).photo).toBeUndefined()
  f.setPrivacy('d1', false)
  f.noteFrame('d1', frame)
  expect(f.remember('after', true).photo).toBeTruthy()
})

test('walkthrough report with photos', () => {
  const { f, frame } = setup()
  f.noteFrame('d1', frame)
  f.walkthroughStart('Conference Room B')
  f.walkthroughNote('TV is mounted crooked', true)
  f.walkthroughNote('Need HDMI cable at table', false)
  const file = f.walkthroughFinish('Two fixes needed.')!
  const html = readFileSync(file, 'utf8')
  expect(html).toContain('TV is mounted crooked')
  expect(html).toContain('<img')
  expect(html).toContain('Two fixes needed.')
  expect(f.walkthrough).toBeUndefined()
})

test('report escapes HTML from speech', () => {
  const { f } = setup()
  f.walkthroughStart('x')
  f.walkthroughNote('<script>alert(1)</script>', false)
  expect(readFileSync(f.walkthroughFinish('')!, 'utf8')).not.toContain('<script>alert')
})

test('shoot best takes sorted keep first', () => {
  const { f, frame } = setup()
  f.noteFrame('d1', frame)
  f.shootStart('Brand A', 'Hook A: ...')
  f.shootTake('Take 1 hook A', 'redo', 'logo cut off', true)
  f.shootTake('Take 2 hook A', 'keep', 'clean', true)
  const r = f.shootFinish('Use take 2.')!
  expect(r.keep).toEqual(['Take 2 hook A'])
  const md = readFileSync(r.file.replace('.html', '.md'), 'utf8')
  expect(md.indexOf('Take 2')).toBeLessThan(md.indexOf('Take 1'))
})

test('meeting notes only while on', () => {
  const { f } = setup()
  expect(f.addTranscript('should not save')).toBe(false)
  f.setMeeting(true)
  expect(f.addTranscript('We decided to launch Monday')).toBe(true)
  const m = f.meetingNotes()
  expect(m.text).toContain('launch Monday')
  expect(existsSync(m.file!)).toBe(true)
  f.setMeeting(false)
  expect(f.addTranscript('after')).toBe(false)
})

test('auto frames throttled to one per 10s', () => {
  const { f, advance } = setup()
  expect(f.allowAutoFrame()).toBe(true)
  expect(f.allowAutoFrame()).toBe(false)
  advance(10_001)
  expect(f.allowAutoFrame()).toBe(true)
})
