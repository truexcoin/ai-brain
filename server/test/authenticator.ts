// A software passkey for tests: makes the same registration and sign-in answers a Mac's Touch ID
// would (ES256, "none" attestation), so the server's real WebAuthn checks run.
import { createHash, generateKeyPairSync, randomBytes, sign } from 'node:crypto'
import { isoCBOR } from '@simplewebauthn/server/helpers'

const b64 = (b: Uint8Array | Buffer) => Buffer.from(b).toString('base64url')
const sha = (b: Uint8Array | string) => createHash('sha256').update(b).digest()

export class SoftPasskey {
  readonly id = randomBytes(16)
  private readonly keys = generateKeyPairSync('ec', { namedCurve: 'P-256' })
  private counter = 0
  readonly rpId: string
  readonly origin: string
  constructor(rpId: string, origin: string) { this.rpId = rpId; this.origin = origin }

  private clientData(type: string, challenge: string, origin = this.origin) {
    return Buffer.from(JSON.stringify({ type, challenge, origin, crossOrigin: false }))
  }

  register(options: { challenge: string }, opts: { origin?: string; uv?: boolean } = {}) {
    const jwk = this.keys.publicKey.export({ format: 'jwk' })
    const cose = isoCBOR.encode(new Map<number, number | Uint8Array>([
      [1, 2], [3, -7], [-1, 1], [-2, Buffer.from(jwk.x!, 'base64url')], [-3, Buffer.from(jwk.y!, 'base64url')],
    ]))
    const idLen = Buffer.alloc(2); idLen.writeUInt16BE(this.id.length)
    const authData = Buffer.concat([sha(this.rpId), Buffer.from([opts.uv === false ? 0x41 : 0x45]), Buffer.alloc(4), Buffer.alloc(16), idLen, this.id, Buffer.from(cose)])
    const att = isoCBOR.encode(new Map<string, unknown>([['fmt', 'none'], ['attStmt', new Map()], ['authData', authData]]) as never)
    return {
      id: b64(this.id), rawId: b64(this.id), type: 'public-key', clientExtensionResults: {}, authenticatorAttachment: 'platform',
      response: { clientDataJSON: b64(this.clientData('webauthn.create', options.challenge, opts.origin)), attestationObject: b64(att), transports: ['internal'] },
    }
  }

  signIn(options: { challenge: string }, opts: { origin?: string; uv?: boolean } = {}) {
    this.counter++
    const count = Buffer.alloc(4); count.writeUInt32BE(this.counter)
    const authData = Buffer.concat([sha(this.rpId), Buffer.from([opts.uv === false ? 0x01 : 0x05]), count])
    const cd = this.clientData('webauthn.get', options.challenge, opts.origin)
    const signature = sign('sha256', Buffer.concat([authData, sha(cd)]), this.keys.privateKey)
    return {
      id: b64(this.id), rawId: b64(this.id), type: 'public-key', clientExtensionResults: {}, authenticatorAttachment: 'platform',
      response: { clientDataJSON: b64(cd), authenticatorData: b64(authData), signature: b64(signature), userHandle: null },
    }
  }
}
