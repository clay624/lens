/**
 * End to end: a fake Claude Code session (MCP client over stdio) on one side,
 * a fake iPhone (TLS + WebSocket) on the other.
 */
import { afterAll, beforeAll, expect, test } from 'bun:test'
import { Client } from '@modelcontextprotocol/sdk/client/index.js'
import { StdioClientTransport } from '@modelcontextprotocol/sdk/client/stdio.js'
import { z } from 'zod'
import { createHash } from 'crypto'
import { existsSync, mkdtempSync } from 'fs'
import { tmpdir } from 'os'
import { join } from 'path'
import tls from 'tls'

const HOME = mkdtempSync(join(tmpdir(), 'lens-e2e-'))
const LAN = 28790 + Math.floor(Math.random() * 500)
const DASH = LAN + 1000
const channelEvents: any[] = []
const verdicts: any[] = []
let client: Client
let token = ''
let fingerprint = ''
const tinyJpeg = Buffer.from('/9j/4AAQSkZJRgABAQEASABIAAD/2wBDAP//////////////////////////////////////////////////////////////////////////////////////wAALCAABAAEBAREA/8QAFAABAAAAAAAAAAAAAAAAAAAAA//EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQEAAD8AN//Z', 'base64')

const dash = (path: string, body?: any, headers: Record<string, string> = {}) =>
  fetch(`http://127.0.0.1:${DASH}${path}`, {
    method: body ? 'POST' : 'GET',
    headers: { host: `127.0.0.1:${DASH}`, 'content-type': 'application/json', 'x-lens': '1', ...headers },
    body: body ? JSON.stringify(body) : undefined,
  })
const lan = (path: string, init: RequestInit = {}) =>
  fetch(`https://127.0.0.1:${LAN}${path}`, { ...init, tls: { rejectUnauthorized: false } } as any)

function peerFingerprint(): Promise<string> {
  return new Promise((res, rej) => {
    const s = tls.connect({ host: '127.0.0.1', port: LAN, rejectUnauthorized: false }, () => {
      res(createHash('sha256').update(s.getPeerCertificate().raw).digest('hex')); s.end()
    })
    s.on('error', rej)
  })
}

type Phone = { ws: WebSocket; inbox: any[]; next: (type: string, ms?: number) => Promise<any> }
function phone(tok: string | null, extraUrl = ''): Promise<Phone> {
  return new Promise((resolve, reject) => {
    const ws = new WebSocket(`wss://127.0.0.1:${LAN}/ws${extraUrl}`, {
      headers: tok ? { authorization: `Bearer ${tok}` } : {},
      tls: { rejectUnauthorized: false },
    } as any)
    const inbox: any[] = []
    ws.onmessage = e => inbox.push(JSON.parse(String(e.data)))
    const next = async (type: string, ms = 4000) => {
      const end = Date.now() + ms
      while (Date.now() < end) {
        const i = inbox.findIndex(m => m.type === type)
        if (i >= 0) return inbox.splice(i, 1)[0]
        await Bun.sleep(25)
      }
      throw new Error(`no ${type}`)
    }
    ws.onopen = () => resolve({ ws, inbox, next })
    ws.onerror = () => reject(new Error('ws refused'))
    ws.onclose = e => reject(new Error(`closed ${e.code}`))
  })
}
const waitFor = async <T>(fn: () => T | undefined, ms = 4000): Promise<T> => {
  const end = Date.now() + ms
  while (Date.now() < end) { const v = fn(); if (v) return v; await Bun.sleep(25) }
  throw new Error('timeout')
}

beforeAll(async () => {
  client = new Client({ name: 'fake-claude-code', version: '0' }, { capabilities: {} })
  client.setNotificationHandler(z.object({ method: z.literal('notifications/claude/channel'), params: z.any() }), n => { channelEvents.push(n.params) })
  client.setNotificationHandler(z.object({ method: z.literal('notifications/claude/channel/permission'), params: z.any() }), n => { verdicts.push(n.params) })
  await client.connect(new StdioClientTransport({
    command: 'bun', args: [join(import.meta.dir, 'server.ts')],
    env: { ...process.env, LENS_HOME: HOME, LENS_NOTES: join(HOME, 'notes'), LENS_PORT: String(LAN), LENS_DASH_PORT: String(DASH), LENS_NO_OPEN: '1' } as any,
    stderr: 'ignore',
  }))
  await waitFor(() => existsSync(join(HOME, 'cert.pem')) || undefined)
  await Bun.sleep(400)
})
afterAll(async () => { await client.close() })

test('channel declares permission relay + reply tool', async () => {
  const caps = client.getServerCapabilities() as any
  expect(caps.experimental['claude/channel']).toBeDefined()
  expect(caps.experimental['claude/channel/permission']).toBeDefined()
  const tools = await client.listTools()
  expect(tools.tools.map(t => t.name).sort()).toEqual(['meeting_notes','remember','reply','shoot_finish','shoot_start','shoot_take','walkthrough_finish','walkthrough_note','walkthrough_start'])
})

test('dashboard refuses spoofed host, missing header, and is not on the LAN port', async () => {
  expect((await dash('/api/state', undefined, { host: 'evil.com' })).status).toBe(403)
  expect((await fetch(`http://127.0.0.1:${DASH}/api/pair`, { method: 'POST', headers: { host: `127.0.0.1:${DASH}` } })).status).toBe(403)
  expect((await lan('/api/state')).status).toBe(404)
})

test('LAN port only speaks TLS', async () => {
  const r = await fetch(`http://127.0.0.1:${LAN}/health`).then(() => 'answered', () => 'refused')
  expect(r).toBe('refused')
})

test('wrong pairing codes lock out', async () => {
  await dash('/api/pair', {})
  const results = []
  for (let i = 0; i < 5; i++) results.push((await (await lan('/pair', { method: 'POST', body: JSON.stringify({ code: '00000001' }) })).json()).error)
  expect(results.slice(0, 4).every(r => r === 'bad')).toBe(true)
  expect(results[4] === 'locked' || results[4] === 'too many tries').toBe(true)
})

test('pairing gives a token, cert fingerprint matches the QR link', async () => {
  const r = await (await dash('/api/pair', {})).json()
  expect(r.svg).toContain('<svg')
  const link = new URL(r.link)
  fingerprint = link.searchParams.get('f')!
  expect(await peerFingerprint()).toBe(fingerprint)
  // fresh IP for the pair limiter isn't possible locally; wait out the bucket
  await Bun.sleep(100)
  let res = await lan('/pair', { method: 'POST', body: JSON.stringify({ code: r.code, name: 'Test iPhone' }) })
  if (res.status === 429) { await Bun.sleep(13_000); res = await lan('/pair', { method: 'POST', body: JSON.stringify({ code: r.code, name: 'Test iPhone' }) }) }
  const j = await res.json()
  expect(j.token).toMatch(/^[0-9a-f]{64}$/)
  token = j.token
  const again = await lan('/pair', { method: 'POST', body: JSON.stringify({ code: r.code }) })
  expect(again.status).not.toBe(200)
}, 20_000)

test('websocket rejects no token and token-in-URL', async () => {
  await expect(phone(null)).rejects.toThrow()
  await expect(phone(null, `?token=${token}`)).rejects.toThrow()
})

test('voice + camera frame reaches Claude, reply comes back', async () => {
  const p = await phone(token)
  expect((await p.next('status')).status).toBe('connected')
  p.ws.send(JSON.stringify({ text: 'what am I looking at', source: 'rayban', image: tinyJpeg.toString('base64') }))
  const ev = await waitFor(() => channelEvents.find(e => e.content === 'what am I looking at'))
  expect(ev.meta.source_cam).toBe('glasses')
  expect(existsSync(ev.meta.file_path)).toBe(true)
  await client.callTool({ name: 'reply', arguments: { chat_id: ev.meta.chat_id, text: 'A **washing machine**.' } })
  const reply = await p.next('reply')
  expect(reply.text).toContain('washing machine')
  p.ws.close()
})

test('non-images are refused', async () => {
  const p = await phone(token)
  const before = channelEvents.length
  p.ws.send(JSON.stringify({ text: 'x', image: Buffer.from('#!/bin/sh\nrm -rf /').toString('base64') }))
  expect((await p.next('error')).error).toBe('not an image')
  await Bun.sleep(200)
  expect(channelEvents.length).toBe(before)
  p.ws.close()
})

test('approval: Claude asks, phone answers, only matching ID counts', async () => {
  const p = await phone(token)
  await p.next('status')
  await client.notification({ method: 'notifications/claude/channel/permission_request' as any, params: { request_id: 'abcde', tool_name: 'Bash', description: 'Send Slack message', input_preview: '{"command":"..."}' } } as any)
  const a = await p.next('approval')
  expect(a.request_id).toBe('abcde')
  p.ws.send(JSON.stringify({ type: 'verdict', request_id: 'zzzzz', behavior: 'allow' }))
  await Bun.sleep(200)
  expect(verdicts.length).toBe(0)
  p.ws.send(JSON.stringify({ type: 'verdict', request_id: 'abcde', behavior: 'allow' }))
  const v = await waitFor(() => verdicts[0])
  expect(v).toEqual({ request_id: 'abcde', behavior: 'allow' })
  // replaying the same answer does nothing
  p.ws.send(JSON.stringify({ type: 'verdict', request_id: 'abcde', behavior: 'allow' }))
  await Bun.sleep(200)
  expect(verdicts.length).toBe(1)
  // spoken "deny <id>" also works
  await client.notification({ method: 'notifications/claude/channel/permission_request' as any, params: { request_id: 'fghij', tool_name: 'Write', description: 'Edit file', input_preview: '' } } as any)
  await p.next('approval')
  p.ws.send(JSON.stringify({ text: 'deny FGHIJ' }))
  const v2 = await waitFor(() => verdicts[1])
  expect(v2).toEqual({ request_id: 'fghij', behavior: 'deny' })
  p.ws.close()
})

test('flooding gets throttled', async () => {
  const p = await phone(token)
  for (let i = 0; i < 30; i++) p.ws.send(JSON.stringify({ text: `spam ${i}` }))
  await p.next('error')
  await Bun.sleep(300)
  expect(channelEvents.filter(e => String(e.content).startsWith('spam')).length).toBeLessThan(12)
  p.ws.close()
})

test('privacy pause: frames are dropped, meeting notes never reach Claude', async () => {
  await Bun.sleep(2500) // let the flood test's rate limit refill
  const p = await phone(token)
  await p.next('status')
  p.ws.send(JSON.stringify({ type: 'privacy', paused: true }))
  await Bun.sleep(150)
  p.ws.send(JSON.stringify({ text: 'paused test', source: 'rayban', image: tinyJpeg.toString('base64') }))
  const ev = await waitFor(() => channelEvents.find(e => e.content === 'paused test'))
  expect(ev.meta.file_path).toBeUndefined()
  expect(ev.meta.camera).toBe('paused')
  p.ws.send(JSON.stringify({ type: 'privacy', paused: false }))
  p.ws.send(JSON.stringify({ type: 'transcript', text: 'secret note while off' }))
  expect((await p.next('error')).error).toBe('meeting notes are off')
  p.ws.send(JSON.stringify({ type: 'meeting', on: true }))
  await Bun.sleep(150)
  const before = channelEvents.length
  p.ws.send(JSON.stringify({ type: 'transcript', text: 'we decided to launch Monday' }))
  await Bun.sleep(300)
  expect(channelEvents.length).toBe(before)
  const r: any = await client.callTool({ name: 'meeting_notes', arguments: {} })
  expect(r.content[0].text).toContain('launch Monday')
  p.ws.send(JSON.stringify({ type: 'meeting', on: false }))
  p.ws.send(JSON.stringify({ type: 'auto_frame', source: 'rayban', image: tinyJpeg.toString('base64') }))
  const auto = await waitFor(() => channelEvents.find(e => e.meta?.kind === 'auto_check'))
  expect(auto.meta.file_path).toBeTruthy()
  const rem: any = await client.callTool({ name: 'remember', arguments: { note: 'business card: Jane Roe' } })
  expect(rem.content[0].text).toContain('with photo')
  p.ws.close()
}, 15_000)

test('removing a phone cuts it off immediately', async () => {
  const p = await phone(token)
  await p.next('status')
  const s = await (await dash('/api/state')).json()
  const closed = new Promise(r => { p.ws.onclose = e => r(e.code) })
  await dash('/api/revoke', { id: s.devices[0].id })
  expect(await closed).toBe(4001)
  await expect(phone(token)).rejects.toThrow()
})
