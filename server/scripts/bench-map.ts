// How long the dashboard map takes for a big Brain (stand-in embedder). node scripts/bench-map.ts <dir> <n>
import { Brain } from '../src/brain.ts'
import { fakeEmbedder } from '../src/embed.ts'
const [dir, n] = [process.argv[2], Number(process.argv[3] || 5000)]
const b = new Brain(`${dir}/bench.db`, fakeEmbedder())
const words = 'tennis drums bakery jazz piano school dog garden car code music travel family work friends'.split(' ')
await b.import(Array.from({ length: n }, (_, i) => ({ id: i + 1, content: `Note ${i} about ${words[i % 15]} and ${words[(i * 7) % 15]} ${i % 97}`,
  category: 'general', source: 'test', created_at: new Date().toISOString(), updated_at: new Date().toISOString() })), [])
let t = Date.now(); await b.map(); console.log(`${n} memories: first map ${Date.now() - t} ms`)
t = Date.now(); await b.map(); console.log(`cached map ${Date.now() - t} ms`)
b.close()
