/**
 * Lens security core: pairing codes, device tokens, rate limits, request checks.
 * Pure logic, no network, so it can be unit tested.
 */
import { createHash, randomBytes, randomInt, timingSafeEqual } from 'crypto'
import { existsSync, mkdirSync, readFileSync, writeFileSync, chmodSync } from 'fs'
import { dirname } from 'path'

export const sha256 = (s: string | Buffer) => createHash('sha256').update(s).digest('hex')

export function safeEqualHex(a: string, b: string): boolean {
  if (a.length !== b.length) return false
  return timingSafeEqual(Buffer.from(a, 'hex'), Buffer.from(b, 'hex'))
}

// ── Paired devices (only token HASHES are stored on disk) ─────────────────────
export type Device = { id: string; name: string; tokenHash: string; pairedAt: string; lastSeen?: string }

export class DeviceStore {
  devices: Device[] = []
  constructor(private file: string) {
    try { this.devices = JSON.parse(readFileSync(file, 'utf8')) } catch { this.devices = [] }
  }
  private save() {
    mkdirSync(dirname(this.file), { recursive: true, mode: 0o700 })
    writeFileSync(this.file, JSON.stringify(this.devices, null, 2), { mode: 0o600 })
    chmodSync(this.file, 0o600)
  }
  add(name: string): { device: Device; token: string } {
    const token = randomBytes(32).toString('hex')
    const device: Device = {
      id: randomBytes(6).toString('hex'),
      name: name.replace(/[^\w .'-]/g, '').slice(0, 40) || 'iPhone',
      tokenHash: sha256(token),
      pairedAt: new Date().toISOString(),
    }
    this.devices.push(device)
    this.save()
    return { device, token }
  }
  /** Returns the device that owns this token, or undefined. Constant-time per device. */
  verify(token: string | null | undefined): Device | undefined {
    if (!token || !/^[0-9a-f]{64}$/.test(token)) return undefined
    const h = sha256(token)
    let found: Device | undefined
    for (const d of this.devices) if (safeEqualHex(d.tokenHash, h)) found = d
    return found
  }
  touch(d: Device) { d.lastSeen = new Date().toISOString(); this.save() }
  revoke(id: string): boolean {
    const n = this.devices.length
    this.devices = this.devices.filter(d => d.id !== id)
    if (this.devices.length !== n) { this.save(); return true }
    return false
  }
}

// ── One-time pairing codes ────────────────────────────────────────────────────
export class Pairing {
  private code?: { hash: string; expires: number }
  private failures = 0
  static readonly TTL_MS = 5 * 60_000
  static readonly MAX_FAILURES = 5

  constructor(private now: () => number = Date.now) {}

  /** New 8-digit code, valid 5 minutes, replaces any older code. */
  start(): string {
    const code = String(randomInt(0, 100_000_000)).padStart(8, '0')
    this.code = { hash: sha256(code), expires: this.now() + Pairing.TTL_MS }
    this.failures = 0
    return code
  }
  get active() { return !!this.code && this.code.expires > this.now() }

  /** Single use. Too many wrong guesses kills the code. */
  consume(code: unknown): 'ok' | 'bad' | 'expired' | 'locked' {
    if (!this.code) return 'expired'
    if (this.code.expires <= this.now()) { this.code = undefined; return 'expired' }
    if (typeof code !== 'string' || !/^\d{8}$/.test(code)) return this.fail()
    if (!safeEqualHex(sha256(code), this.code.hash)) return this.fail()
    this.code = undefined
    this.failures = 0
    return 'ok'
  }
  private fail(): 'bad' | 'locked' {
    this.failures++
    if (this.failures >= Pairing.MAX_FAILURES) { this.code = undefined; return 'locked' }
    return 'bad'
  }
}

// ── Token bucket rate limiter, per key ────────────────────────────────────────
export class RateLimiter {
  private buckets = new Map<string, { tokens: number; at: number }>()
  constructor(private perSec: number, private burst: number, private now: () => number = Date.now) {}
  take(key: string): boolean {
    const t = this.now()
    const b = this.buckets.get(key) ?? { tokens: this.burst, at: t }
    b.tokens = Math.min(this.burst, b.tokens + ((t - b.at) / 1000) * this.perSec)
    b.at = t
    if (b.tokens < 1) { this.buckets.set(key, b); return false }
    b.tokens -= 1
    this.buckets.set(key, b)
    return true
  }
}

// ── Request helpers ───────────────────────────────────────────────────────────
export function bearer(req: Request): string | null {
  const h = req.headers.get('authorization') ?? ''
  const m = /^Bearer ([0-9a-f]{64})$/.exec(h)
  return m ? m[1] : null
}

/** For the loopback-only dashboard: blocks DNS rebinding and cross-site requests from web pages. */
export function isLocalDashboardRequest(req: Request, port: number): boolean {
  const host = (req.headers.get('host') ?? '').toLowerCase()
  if (host !== `localhost:${port}` && host !== `127.0.0.1:${port}`) return false
  const origin = req.headers.get('origin')
  if (origin && origin !== `http://localhost:${port}` && origin !== `http://127.0.0.1:${port}`) return false
  const site = req.headers.get('sec-fetch-site')
  if (site && site !== 'same-origin' && site !== 'none') return false
  return true
}

/** Only accept real JPEG/PNG bytes. */
export function imageKind(buf: Uint8Array): 'jpg' | 'png' | null {
  if (buf.length > 3 && buf[0] === 0xff && buf[1] === 0xd8 && buf[2] === 0xff) return 'jpg'
  if (buf.length > 8 && buf[0] === 0x89 && buf[1] === 0x50 && buf[2] === 0x4e && buf[3] === 0x47) return 'png'
  return null
}

export const VERDICT_RE = /^\s*(y|yes|approve|allow|n|no|deny)\s+([a-km-z]{5})\s*$/i
export const REQUEST_ID_RE = /^[a-km-z]{5}$/

/** Strip control/bidi characters and cap length before text reaches Claude. */
export function cleanText(s: unknown, max = 4000): string {
  if (typeof s !== 'string') return ''
  return s.replace(/[\u0000-\u0008\u000b\u000c\u000e-\u001f\u007f​-‏‪-‮⁦-⁩]/g, '').slice(0, max).trim()
}

export function ensureDir(p: string) {
  if (!existsSync(p)) mkdirSync(p, { recursive: true, mode: 0o700 })
}
