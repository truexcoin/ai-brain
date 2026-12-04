// Embeddings: gte-small, the same model Supabase runs, so the connector's thresholds (0.8 match,
// 0.86 link, 0.985 duplicate) mean the same here. Mean pooled and normalised, 384 numbers.
// The model is downloaded once (`npm run model`) into MODEL_DIR and only ever read from disk.
import { createHash } from 'node:crypto'
import os from 'node:os'

export type Embedder = (text: string) => Promise<Float32Array>

export const MODEL_ID = 'Supabase/gte-small'

export async function gteSmall(modelDir: string): Promise<Embedder> {
  const t = await import('@huggingface/transformers')
  t.env.allowRemoteModels = false
  t.env.allowLocalModels = true
  t.env.localModelPath = modelDir
  // As many threads as the machine really has for us (a container sees the host's cores, not its own).
  const threads = Math.max(1, Math.min(4, os.availableParallelism()))
  const extract = await t.pipeline('feature-extraction', MODEL_ID, {
    dtype: 'fp32', session_options: { intraOpNumThreads: threads, interOpNumThreads: 1 },
  })
  // One at a time: the model isn't built for overlapping calls, and they're quick (~10 ms).
  let queue: Promise<unknown> = Promise.resolve()
  return (text: string) => {
    const run = queue.then(async () => {
      const out = await extract(text, { pooling: 'mean', normalize: true })
      return Float32Array.from(out.data as Float32Array)
    })
    queue = run.catch(() => undefined)
    return run
  }
}

/** Downloads the model into modelDir (deploy time only). */
export async function downloadModel(modelDir: string): Promise<void> {
  const t = await import('@huggingface/transformers')
  t.env.allowRemoteModels = true
  t.env.cacheDir = modelDir
  t.env.localModelPath = modelDir
  const extract = await t.pipeline('feature-extraction', MODEL_ID, { dtype: 'fp32' })
  await extract('test', { pooling: 'mean', normalize: true })
}

/**
 * For tests: a deterministic stand-in. Texts that share words get similar vectors, identical texts
 * (ignoring case and punctuation) get identical ones, so duplicates and search behave plausibly.
 */
export function fakeEmbedder(): Embedder {
  return async (text: string) => {
    const v = new Float32Array(384)
    const words = text.toLowerCase().match(/[\p{L}\p{N}]+/gu) ?? []
    for (const w of words) {
      const h = createHash('sha256').update(w).digest()
      for (let k = 0; k < 6; k++) v[h.readUInt16BE(k * 2) % 384] += 1
    }
    v[0] += 0.5   // every text shares a little, like real embeddings do
    let n = 0
    for (const x of v) n += x * x
    n = Math.sqrt(n) || 1
    for (let i = 0; i < v.length; i++) v[i] /= n
    return v
  }
}
