// TWISEND fare-quote: road distance for a parcel, calculated on the server.
// Google Routes API (avoidTolls, regionCode KE) so boda routes avoid the Nairobi Expressway.
// Falls back to OpenStreetMap (Nominatim + OSRM, toll roads excluded) if Google is not configured or fails.
// The distance is stored in public.fare_quotes; create_booking() prices the parcel from that row,
// so the browser can never choose its own price.
//
// Secrets: GOOGLE_MAPS_API_KEY (optional but recommended). SUPABASE_URL / SUPABASE_SERVICE_ROLE_KEY are built in.
import { createClient } from "jsr:@supabase/supabase-js@2";

const GOOGLE_KEY = Deno.env.get("GOOGLE_MAPS_API_KEY") ?? "";
const sb = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
  auth: { persistSession: false },
});

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...CORS, "Content-Type": "application/json" } });

const norm = (s: string) => s.toLowerCase().replace(/\s+/g, " ").trim();
const withKenya = (s: string) => (/kenya/i.test(s) ? s : `${s}, Kenya`);
const inKenya = (lat: number, lng: number) => lat > -5.5 && lat < 5.5 && lng > 33.5 && lng < 42.5;

// display-only copy of public.tw_fare(); the database recalculates the real fare at booking
const fare = (tier: "standard" | "heavy", km: number) => {
  const base = tier === "heavy" ? 200 : 160, rate = tier === "heavy" ? 30 : 25;
  return Math.ceil((base + Math.max(0, km - 3) * rate) / 5) * 5;
};

type Route = { km: number; p: [number, number] | null; d: [number, number] | null; provider: string };

async function viaGoogle(pickup: string, dropoff: string): Promise<Route> {
  const r = await fetch("https://routes.googleapis.com/directions/v2:computeRoutes", {
    method: "POST",
    signal: AbortSignal.timeout(10000),
    headers: {
      "Content-Type": "application/json",
      "X-Goog-Api-Key": GOOGLE_KEY,
      "X-Goog-FieldMask": "routes.distanceMeters,routes.legs.startLocation,routes.legs.endLocation",
    },
    body: JSON.stringify({
      origin: { address: withKenya(pickup) },
      destination: { address: withKenya(dropoff) },
      travelMode: "DRIVE",
      routingPreference: "TRAFFIC_UNAWARE",
      routeModifiers: { avoidTolls: true },
      regionCode: "KE",
      languageCode: "en",
      units: "METRIC",
    }),
  });
  if (!r.ok) throw new Error(`google ${r.status} ${(await r.text()).slice(0, 200)}`);
  const j = await r.json();
  const rt = j.routes?.[0];
  if (!rt?.distanceMeters) throw new Error("google: no route");
  const a = rt.legs?.[0]?.startLocation?.latLng, b = rt.legs?.[rt.legs.length - 1]?.endLocation?.latLng;
  return {
    km: rt.distanceMeters / 1000,
    p: a ? [a.latitude, a.longitude] : null,
    d: b ? [b.latitude, b.longitude] : null,
    provider: "google",
  };
}

async function geocodeOsm(q: string): Promise<[number, number]> {
  const u = `https://nominatim.openstreetmap.org/search?format=json&limit=1&countrycodes=ke&q=${encodeURIComponent(/nairobi/i.test(q) ? q : `${q}, Nairobi, Kenya`)}`;
  const r = await fetch(u, { signal: AbortSignal.timeout(8000), headers: { "User-Agent": "TWISEND-fare-quote/1.0 (twisend.co.ke)" } });
  if (!r.ok) throw new Error(`nominatim ${r.status}`);
  const a = await r.json();
  if (!a?.[0]) throw new Error("nominatim: not found");
  return [Number(a[0].lat), Number(a[0].lon)];
}

async function viaOsm(pickup: string, dropoff: string): Promise<Route> {
  const [p, d] = await Promise.all([geocodeOsm(pickup), geocodeOsm(dropoff)]);
  const path = `${p[1]},${p[0]};${d[1]},${d[0]}?overview=false`;
  let r = await fetch(`https://router.project-osrm.org/route/v1/driving/${path}&exclude=toll`, { signal: AbortSignal.timeout(10000) });
  if (!r.ok) r = await fetch(`https://router.project-osrm.org/route/v1/driving/${path}`, { signal: AbortSignal.timeout(10000) });
  if (!r.ok) throw new Error(`osrm ${r.status}`);
  const j = await r.json();
  if (!j.routes?.[0]) throw new Error("osrm: no route");
  return { km: j.routes[0].distance / 1000, p, d, provider: "osm" };
}

// best-effort per-IP limiter (instance memory) to protect the Google budget; also cap the key in Google Cloud
const hits = new Map<string, number[]>();
function limited(ip: string) {
  const now = Date.now(), a = (hits.get(ip) ?? []).filter((t) => t > now - 10 * 60 * 1000);
  if (a.length >= 40) { hits.set(ip, a); return true; }
  a.push(now); hits.set(ip, a); return false;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { status: 204, headers: CORS });
  if (req.method !== "POST") return json({ error: "method_not_allowed" }, 405);
  const ip = (req.headers.get("x-forwarded-for") ?? "unknown").split(",")[0].trim();
  if (limited(ip)) return json({ error: "too_many_requests" }, 429);

  let body: { pickup?: unknown; dropoff?: unknown };
  try { body = await req.json(); } catch { return json({ error: "invalid_json" }, 400); }
  const pickup = typeof body.pickup === "string" ? body.pickup.trim() : "";
  const dropoff = typeof body.dropoff === "string" ? body.dropoff.trim() : "";
  if (pickup.length < 3 || pickup.length > 300 || dropoff.length < 3 || dropoff.length > 300) {
    return json({ error: "invalid_address" }, 400);
  }

  const key = `${norm(pickup)}|${norm(dropoff)}`;
  const reply = (q: { id: string; distance_km: number; provider: string; expires_at: string;
                       pickup_lat: number | null; pickup_lng: number | null; dropoff_lat: number | null; dropoff_lng: number | null }) =>
    json({
      quote_id: q.id, distance_km: Number(q.distance_km), provider: q.provider, expires_at: q.expires_at,
      pickup: q.pickup_lat != null ? { lat: q.pickup_lat, lng: q.pickup_lng } : null,
      dropoff: q.dropoff_lat != null ? { lat: q.dropoff_lat, lng: q.dropoff_lng } : null,
      fares: { standard: fare("standard", Number(q.distance_km)), heavy: fare("heavy", Number(q.distance_km)) },
    });

  // reuse a recent quote for the same two addresses (saves Google calls)
  const soon = new Date(Date.now() + 30 * 60 * 1000).toISOString();
  const { data: hit } = await sb.from("fare_quotes").select("*").eq("cache_key", key).gt("expires_at", soon)
    .order("created_at", { ascending: false }).limit(1).maybeSingle();
  if (hit) return reply(hit);

  let route: Route | null = null;
  const errs: string[] = [];
  if (GOOGLE_KEY) { try { route = await viaGoogle(pickup, dropoff); } catch (e) { errs.push(String(e)); } }
  if (!route) { try { route = await viaOsm(pickup, dropoff); } catch (e) { errs.push(String(e)); } }
  if (!route) { console.error("fare-quote failed:", errs.join(" | ")); return json({ error: "distance_unavailable" }, 502); }

  const km = Math.min(2000, Math.max(0.1, Math.round(route.km * 10) / 10));
  const ok = (c: [number, number] | null) => (c && inKenya(c[0], c[1]) ? c : null);
  const p = ok(route.p), d = ok(route.d);
  const { data: row, error } = await sb.from("fare_quotes").insert({
    cache_key: key, pickup_text: pickup, dropoff_text: dropoff, distance_km: km, provider: route.provider,
    pickup_lat: p?.[0] ?? null, pickup_lng: p?.[1] ?? null, dropoff_lat: d?.[0] ?? null, dropoff_lng: d?.[1] ?? null,
    expires_at: new Date(Date.now() + 3 * 60 * 60 * 1000).toISOString(),
  }).select("*").single();
  if (error || !row) { console.error("fare-quote insert failed:", error?.message); return json({ error: "quote_failed" }, 500); }
  return reply(row);
});
