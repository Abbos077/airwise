AirWise prototype - how to open it outside Claude

The app needs to be served by a web server (double-clicking index.html will not load the data).

Option A - Put it online (free, gives a https link; "Use my location" works):
  1. Go to https://app.netlify.com/drop
  2. Drag this whole "airwise" folder onto the page.
  3. Sign up / log in when asked so the site stays online. You get a link like https://something.netlify.app

Option B - GitHub Pages (free, good for the group):
  1. Create a new public repository on github.com.
  2. Upload all files in this folder (index.html, d3.min.js, data.json, districts.json, places.json).
  3. Settings > Pages > Source: "Deploy from a branch", branch "main", folder "/ (root)" > Save.
  4. After a minute the site is at https://<your-username>.github.io/<repo-name>/

Option C - On your own laptop only (for the demo, works offline):
  1. Open a terminal in this folder.
  2. Run:  python -m http.server 8000
  3. Open http://localhost:8000 in Chrome.
  "Use my location" also works here (localhost counts as secure).

How the data stays current
  - When the page opens it fetches live air quality, weather and river data from
    Open-Meteo (free, no key) and keeps it for an hour in the browser.
  - If that fails (offline demo, Open-Meteo down or rate-limited) it falls back to
    data.json / districts.json and shows a banner saying how old they are.
  - Those fallback files are refreshed weekly by the "Update data" GitHub Action
    (.github/workflows/update-data.yml). You can also run it by hand:
        python scripts/update_data.py
    or from GitHub: Actions > Update data > Run workflow.

Sensor planning (Google OR-Tools)
  Admin > Sensor planning shows where N air sensors should go to cover the most
  people, weighted by each district's pollution and flood risk. The plan is a
  maximum coverage model solved with OR-Tools CP-SAT:
        pip install ortools
        python scripts/place_sensors.py      (writes sensors.json)
  The weekly "Update data" Action reruns it so the plan follows the latest data.

Database (Supabase)
  Every screen that saves something (sign in, register, health profile, saved
  places, alerts, notifications, check-ins, feedback, admin rules, users, data
  sources, model versions) reads and writes the Supabase database through one
  Edge Function: supabase/functions/api. The website holds no database key; it
  signs in and sends a session token signed by the function.

  One-time setup, from the repository root:
        supabase login
        supabase link --project-ref <your project ref>
        supabase secrets set AIRWISE_SESSION_SECRET=<a long random string>
        supabase functions deploy api --no-verify-jwt
  Then run docs/database/supabase.sql once in the SQL editor (tables + data).
  The function reads the database URL from Supabase itself (SUPABASE_DB_URL).
