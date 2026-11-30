// Server-side gate for translations_cache writes. Previously the browser
// wrote directly to this public table (insert policy: `with check (true)`),
// so anyone could poison the shared cache with an arbitrary source/
// translated pair via the REST API, no UI needed. This function is now the
// only writer: it calls the translation API itself and only ever inserts a
// pair it generated. The insert RLS policy on translations_cache should be
// dropped once this is deployed (see migration_lock_down_write_paths.sql).
import { createClient } from "jsr:@supabase/supabase-js@2.119.2"

// Both callers of this are invoked cross-origin from the browser (the site
// lives on GitHub Pages, functions live on *.supabase.co), so every response
// needs a matching CORS header. Only the production origin and local dev
// servers are allowed — never a wildcard, since this function writes data.
const ALLOWED_ORIGINS = new Set([
  "https://kenjisatolove.github.io",
  "http://localhost:5173",
  "http://127.0.0.1:5173",
])

function corsHeaders(origin: string | null): Record<string, string> {
  const headers: Record<string, string> = {
    "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    Vary: "Origin",
  }
  if (origin && ALLOWED_ORIGINS.has(origin)) {
    headers["Access-Control-Allow-Origin"] = origin
  }
  return headers
}

function handleOptions(req: Request): Response | null {
  if (req.method !== "OPTIONS") return null
  const origin = req.headers.get("origin")
  if (origin && !ALLOWED_ORIGINS.has(origin)) {
    return new Response("Forbidden", { status: 403, headers: corsHeaders(origin) })
  }
  return new Response("ok", { headers: corsHeaders(origin) })
}

const MAX_LEN = 2000
const MYMEMORY_MAX_BYTES = 500
const RATE_WINDOW_MS = 10 * 60 * 1000 // 10 minutes
const MAX_MISSES_PER_WINDOW = 60
const MAX_IP_BUCKETS = 5000
const missHitsByIp = new Map<string, number[]>()

function checkMissRateLimit(req: Request): boolean {
  // Prefer edge-verified client IP headers over leftmost client-spoofable x-forwarded-for
  const cfIp = req.headers.get("cf-connecting-ip")?.trim()
  const realIp = req.headers.get("x-real-ip")?.trim()
  const forwarded = req.headers.get("x-forwarded-for") || ""
  const parts = forwarded.split(",").map((p) => p.trim()).filter(Boolean)
  const ip = cfIp || realIp || (parts.length ? parts[parts.length - 1] : "unknown")
  const now = Date.now()
  const recent = (missHitsByIp.get(ip) || []).filter((ts) => now - ts < RATE_WINDOW_MS)
  if (recent.length >= MAX_MISSES_PER_WINDOW) {
    missHitsByIp.set(ip, recent)
    return false
  }
  recent.push(now)
  missHitsByIp.delete(ip)
  missHitsByIp.set(ip, recent)
  if (missHitsByIp.size > MAX_IP_BUCKETS) {
    for (const [key, times] of missHitsByIp) {
      if (!times.some((ts) => now - ts < RATE_WINDOW_MS)) missHitsByIp.delete(key)
      if (missHitsByIp.size <= MAX_IP_BUCKETS) break
    }
    while (missHitsByIp.size > MAX_IP_BUCKETS) {
      const oldestKey = missHitsByIp.keys().next().value
      if (oldestKey === undefined) break
      missHitsByIp.delete(oldestKey)
    }
  }
  return true
}

const MYMEMORY_ERROR_PREFIXES = [
  "QUERY LENGTH LIMIT EXCEEDED",
  "MYMEMORY WARNING:",
  "PLEASE SELECT",
  "INVALID LANGUAGE",
  "NO QUERY SPECIFIED",
]

// Verify the requested text actually belongs to a catalog product or active
// community listing so arbitrary external strings cannot fill translations_cache
// or exhaust the upstream MyMemory API quota.
async function isKnownCatalogOrListingText(
  supabase: ReturnType<typeof createClient>,
  text: string,
): Promise<boolean> {
  const [prodName, prodDesc, listTitle, listDesc] = await Promise.all([
    supabase.from("products").select("id").eq("name", text).limit(1).maybeSingle(),
    supabase.from("products").select("id").eq("description", text).limit(1).maybeSingle(),
    supabase.from("listings").select("id").eq("status", "active").eq("title", text).limit(1).maybeSingle(),
    supabase.from("listings").select("id").eq("status", "active").eq("description", text).limit(1).maybeSingle(),
  ])
  return Boolean(prodName.data || prodDesc.data || listTitle.data || listDesc.data)
}

Deno.serve(async (req) => {
  const preflight = handleOptions(req)
  if (preflight) return preflight
  const headers = { ...corsHeaders(req.headers.get("origin")), "Content-Type": "application/json" }

  if (req.method !== "POST") {
    return new Response(JSON.stringify({ error: "Method not allowed" }), { status: 405, headers })
  }

  let body: { source_text?: unknown }
  try {
    const parsed = await req.json()
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) throw new Error("not an object")
    body = parsed as { source_text?: unknown }
  } catch {
    return new Response(JSON.stringify({ error: "Invalid JSON" }), { status: 400, headers })
  }

  const sourceText = typeof body.source_text === "string" ? body.source_text.trim() : ""
  if (!sourceText || sourceText.length > MAX_LEN) {
    return new Response(JSON.stringify({ error: "Invalid source_text" }), { status: 400, headers })
  }

  const supabase = createClient(
    Deno.env.get("SUPABASE_URL")!,
    Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
  )

  const { data: cached, error: cacheError } = await supabase
    .from("translations_cache")
    .select("translated_text")
    .eq("source_text", sourceText)
    .maybeSingle()
  if (cacheError) {
    return new Response(JSON.stringify({ translated_text: sourceText }), { status: 200, headers })
  }
  if (cached?.translated_text) {
    return new Response(JSON.stringify({ translated_text: cached.translated_text }), { status: 200, headers })
  }

  if (!checkMissRateLimit(req)) {
    return new Response(JSON.stringify({ error: "Rate limit exceeded" }), { status: 429, headers })
  }

  if (new TextEncoder().encode(sourceText).length > MYMEMORY_MAX_BYTES) {
    return new Response(JSON.stringify({ translated_text: sourceText }), { status: 200, headers })
  }

  if (!(await isKnownCatalogOrListingText(supabase, sourceText))) {
    return new Response(JSON.stringify({ translated_text: sourceText }), { status: 200, headers })
  }

  for (let attempt = 0; attempt < 3; attempt += 1) {
    try {
      const res = await fetch(
        `https://api.mymemory.translated.net/get?q=${encodeURIComponent(sourceText)}&langpair=lv|en&de=hello@trackapart.lv`,
        { signal: AbortSignal.timeout(5000) },
      )
      if (!res.ok) continue
      const json = await res.json()
      const translated = json?.responseData?.translatedText
      const upper = typeof translated === "string" ? translated.trim().toUpperCase() : ""
      const isUpstreamError = MYMEMORY_ERROR_PREFIXES.some((prefix) => upper.startsWith(prefix))
      if (
        json?.responseStatus === 200 &&
        !json?.quotaFinished &&
        !isUpstreamError &&
        typeof translated === "string" &&
        translated.length > 0 &&
        translated.length <= MAX_LEN &&
        translated.toLowerCase() !== sourceText.toLowerCase()
      ) {
        await supabase
          .from("translations_cache")
          .upsert({ source_text: sourceText, translated_text: translated }, {
            onConflict: "source_text",
            ignoreDuplicates: true,
          })
        return new Response(JSON.stringify({ translated_text: translated }), { status: 200, headers })
      }
    } catch {
      // offline, timeout, or API hiccup — fall through to retry
    }
    if (attempt < 2) await new Promise((resolve) => setTimeout(resolve, 500))
  }

  return new Response(JSON.stringify({ translated_text: sourceText }), { status: 200, headers })
})
