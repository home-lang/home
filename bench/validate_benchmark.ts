// Benchmark: Home compiler-generated `validate<T>` guards (#789) vs Zod on identical schemas.
//
// Run:
//   bun bench/validate_benchmark.ts
//   ZOD_PATH=/path/to/zod/index.js bun bench/validate_benchmark.ts

interface Address {
  city: string
  zip?: string
}

interface User {
  id: number
  name: string
  role: 'admin' | 'member' | 'guest'
  active: boolean
  tags: string[]
  coords: [number, number, string?]
  address: Address
}

type ApiEvent =
  | { kind: 'created', user: User }
  | { kind: 'deleted', id: number, reason?: string }

// Exact JS output emitted by `packages/validation/src/type_validator.zig`
// for `validate<ApiEvent>(_v)` (O(1) discriminated-union switch + inlined field checks).
function homeValidateApiEvent(_v: unknown): _v is ApiEvent {
  return (
    typeof _v === 'object' && _v !== null && !Array.isArray(_v) && (() => {
      const v = _v as Record<string, any>
      switch (v.kind) {
        case 'created':
          return (
            v.kind === 'created'
            && typeof v.user === 'object' && v.user !== null && !Array.isArray(v.user)
            && typeof v.user.id === 'number' && Number.isFinite(v.user.id)
            && typeof v.user.name === 'string'
            && (v.user.role === 'admin' || v.user.role === 'member' || v.user.role === 'guest')
            && typeof v.user.active === 'boolean'
            && Array.isArray(v.user.tags) && (() => {
              for (let i = 0; i < v.user.tags.length; i++) {
                if (typeof v.user.tags[i] !== 'string')
                  return false
              }
              return true
            })()
            && Array.isArray(v.user.coords) && v.user.coords.length >= 2 && v.user.coords.length <= 3
            && typeof v.user.coords[0] === 'number' && Number.isFinite(v.user.coords[0])
            && typeof v.user.coords[1] === 'number' && Number.isFinite(v.user.coords[1])
            && (v.user.coords.length <= 2 || v.user.coords[2] === undefined || typeof v.user.coords[2] === 'string')
            && typeof v.user.address === 'object' && v.user.address !== null && !Array.isArray(v.user.address)
            && typeof v.user.address.city === 'string'
            && (v.user.address.zip === undefined || typeof v.user.address.zip === 'string')
          )
        case 'deleted':
          return (
            v.kind === 'deleted'
            && typeof v.id === 'number' && Number.isFinite(v.id)
            && (v.reason === undefined || typeof v.reason === 'string')
          )
        default:
          return false
      }
    })()
  )
}

const VALID_CREATED: ApiEvent = {
  kind: 'created',
  user: {
    id: 42,
    name: 'Ada Lovelace',
    role: 'admin',
    active: true,
    tags: ['compiler', 'systems', 'ts'],
    coords: [51.5, -0.12, 'LON'],
    address: { city: 'London', zip: 'SW1A' },
  },
}

const VALID_DELETED: ApiEvent = {
  kind: 'deleted',
  id: 99,
  reason: 'user-requested',
}

const INVALID_EVENT = {
  kind: 'created',
  user: {
    id: 42,
    name: 'Ada',
    role: 'invalid-role',
    active: true,
    tags: ['ok'],
    coords: [1, 2],
    address: { city: 'London' },
  },
}

const SAMPLES = [VALID_CREATED, VALID_DELETED, INVALID_EVENT]
const ITERATIONS = 300_000

function bench(fn: (x: unknown) => boolean): { ms: number, opsPerSec: number, validCount: number } {
  // Warmup
  let w = 0
  for (let i = 0; i < 10_000; i++) {
    if (fn(SAMPLES[i % 3]))
      w++
  }
  const t0 = performance.now()
  let validCount = 0
  for (let i = 0; i < ITERATIONS; i++) {
    if (fn(SAMPLES[i % 3]))
      validCount++
  }
  const ms = performance.now() - t0
  if (w === -1)
    console.log(w)
  return { ms, opsPerSec: (ITERATIONS / ms) * 1000, validCount }
}

async function loadZod(): Promise<any | null> {
  const envPath = process.env.ZOD_PATH
  if (envPath) {
    try {
      return await import(envPath)
    }
    catch {
      return null
    }
  }
  try {
    return await import('zod')
  }
  catch {
    return null
  }
}

async function main() {
  const homeRes = bench(homeValidateApiEvent)
  console.log(
    `Home validate<ApiEvent>: ${homeRes.ms.toFixed(2)} ms (${Math.round(homeRes.opsPerSec).toLocaleString()} ops/s, valid=${homeRes.validCount})`,
  )

  const zodMod = await loadZod()
  if (!zodMod) {
    console.log('Zod not installed (set ZOD_PATH=/path/to/zod/index.js to compare directly against Zod)')
    return
  }

  const z = zodMod.z ?? zodMod.default ?? zodMod
  const AddressSchema = z.object({
    city: z.string(),
    zip: z.string().optional(),
  })
  const UserSchema = z.object({
    id: z.number(),
    name: z.string(),
    role: z.enum(['admin', 'member', 'guest']),
    active: z.boolean(),
    tags: z.array(z.string()),
    coords: z.union([
      z.tuple([z.number(), z.number()]),
      z.tuple([z.number(), z.number(), z.string().optional()]),
    ]),
    address: AddressSchema,
  })
  const ApiEventSchema = z.discriminatedUnion('kind', [
    z.object({ kind: z.literal('created'), user: UserSchema }),
    z.object({ kind: z.literal('deleted'), id: z.number(), reason: z.string().optional() }),
  ])

  const zodRes = bench(x => ApiEventSchema.safeParse(x).success)
  console.log(
    `Zod safeParse(ApiEvent): ${zodRes.ms.toFixed(2)} ms (${Math.round(zodRes.opsPerSec).toLocaleString()} ops/s, valid=${zodRes.validCount})`,
  )
  if (homeRes.validCount !== zodRes.validCount) {
    throw new Error(`Result mismatch: home=${homeRes.validCount} vs zod=${zodRes.validCount}`)
  }
  const speedup = zodRes.ms / homeRes.ms
  console.log(`Speedup (Home validate<T> vs Zod): ${speedup.toFixed(2)}x faster`)
}

await main()
