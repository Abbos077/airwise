import postgres from "npm:postgres@3.4.5";
import { makeHandler } from "./handler.js";

// SUPABASE_DB_URL is provided by Supabase; AIRWISE_SESSION_SECRET is set with
// `supabase secrets set`. Neither ever reaches the website.
const sql = postgres(Deno.env.get("SUPABASE_DB_URL")!, { max: 3, prepare: false });
const handler = makeHandler(sql, Deno.env.get("AIRWISE_SESSION_SECRET")!, {
  allowOrigin: Deno.env.get("AIRWISE_ALLOW_ORIGIN") ?? "*",
});

Deno.serve(handler);
