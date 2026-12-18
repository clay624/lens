import { describe, expect, test } from 'bun:test'
import { mkdtempSync, readFileSync, statSync } from 'fs'
import { tmpdir } from 'os'
import { join } from 'path'
import { DeviceStore, Pairing, RateLimiter, bearer, cleanText, imageKind, isLocalDashboardRequest, VERDICT_RE } from './security'

describe('pairing', () => {
  test('code works once', () => {
    const p = new Pairing()
    const c = p.start()
    expect(c).toMatch(/^\d{8}$/)
    expect(p.consume(c)).toBe('ok')
    expect(p.consume(c)).toBe('expired')
  })
  test('expires after 5 minutes', () => {
    let t = 0
    const p = new Pairing(() => t)
    const c = p.start()
    t = 5 * 60_000 + 1
    expect(p.consume(c)).toBe('expired')
  })
  test('5 wrong guesses kills the code', () => {
    const p = new Pairing()
    const c = p.start()
    for (let i = 0; i < 4; i++) expect(p.consume('00000000' === c ? '11111111' : '00000000')).toBe('bad')
    expect(p.consume('00000000' === c ? '11111111' : '00000000')).toBe('locked')
    expect(p.consume(c)).toBe('expired')
  })
  test('junk input is a failure, not a crash', () => {
    const p = new Pairing(); p.start()
    expect(p.consume(undefined)).toBe('bad')
    expect(p.consume({})).toBe('bad')
  })
})

describe('devices', () => {
  const file = join(mkdtempSync(join(tmpdir(), 'lens-')), 'devices.json')
  const store = new DeviceStore(file)
  const { device, token } = store.add('Sam iPhone <script>')
  test('only the hash is stored, file is private', () => {
    const raw = readFileSync(file, 'utf8')
    expect(raw).not.toContain(token)
    expect(statSync(file).mode & 0o777).toBe(0o600)
    expect(device.name).toBe('Sam iPhone script')
  })
  test('verify', () => {
    expect(store.verify(token)?.id).toBe(device.id)
    expect(store.verify('a'.repeat(64))).toBeUndefined()
    expect(store.verify('not hex')).toBeUndefined()
    expect(store.verify(null)).toBeUndefined()
  })
  test('revoke', () => {
    expect(store.revoke(device.id)).toBe(true)
    expect(store.verify(token)).toBeUndefined()
    expect(new DeviceStore(file).verify(token)).toBeUndefined()
  })
})

test('rate limiter', () => {
  let t = 0
  const r = new RateLimiter(1, 2, () => t)
  expect(r.take('a')).toBe(true); expect(r.take('a')).toBe(true); expect(r.take('a')).toBe(false)
  expect(r.take('b')).toBe(true)
  t = 1000; expect(r.take('a')).toBe(true)
})

test('bearer only from header, never query', () => {
  const tok = 'ab'.repeat(32)
  expect(bearer(new Request('https://x/ws', { headers: { authorization: `Bearer ${tok}` } }))).toBe(tok)
  expect(bearer(new Request(`https://x/ws?token=${tok}`))).toBeNull()
})

test('dashboard blocks spoofed host, foreign origin, cross-site', () => {
  const ok = new Request('http://localhost:18791/api/state', { headers: { host: 'localhost:18791' } })
  expect(isLocalDashboardRequest(ok, 18791)).toBe(true)
  expect(isLocalDashboardRequest(new Request('http://x/', { headers: { host: 'evil.com:18791' } }), 18791)).toBe(false)
  expect(isLocalDashboardRequest(new Request('http://x/', { headers: { host: 'localhost:18791', origin: 'https://evil.com' } }), 18791)).toBe(false)
  expect(isLocalDashboardRequest(new Request('http://x/', { headers: { host: 'localhost:18791', 'sec-fetch-site': 'cross-site' } }), 18791)).toBe(false)
})

test('image sniffing', () => {
  expect(imageKind(new Uint8Array([0xff, 0xd8, 0xff, 0xe0]))).toBe('jpg')
  expect(imageKind(new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0, 0, 0, 0, 0]))).toBe('png')
  expect(imageKind(new TextEncoder().encode('#!/bin/sh'))).toBeNull()
})

test('text cleaning strips hidden characters', () => {
  expect(cleanText('hi‮evil\u0000')).toBe('hievil')
  expect(cleanText(5)).toBe('')
  expect(cleanText('x'.repeat(9000)).length).toBe(4000)
})

test('verdict parsing', () => {
  expect(VERDICT_RE.exec('yes abcde')?.[2]).toBe('abcde')
  expect(VERDICT_RE.exec('Approve ABCDE')?.[1]).toBe('Approve')
  expect(VERDICT_RE.exec('yes abcdl')).toBeNull()
  expect(VERDICT_RE.exec('yes please do it')).toBeNull()
})
