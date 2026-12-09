# Traffic

`traffic` is a reusable V module that records privacy-conscious visit events in
PostgreSQL and renders a complete, self-contained traffic dashboard. Events are
partitioned by `site_id`, so multiple sites may safely share the same database.
It stores timestamps, normalized referrer host and URL, user-agent, country code and bot
classification; it never accepts or stores IP addresses.

## Install

```sh
v install medvednikov.traffic
```

This also installs its bot classifier dependency, `medvednikov.botdetect`.
Import the module as `medvednikov.traffic`; it is still referred to as
`traffic` in code:

```v
import medvednikov.traffic
```

A site can also list `'medvednikov.traffic'` under `dependencies` in its
`v.mod`.

## Use from a sibling checkout

With this module checked out at `~/code/traffic`, compile a V site with its
parent folder on V's lookup path and use `import traffic`:

```sh
v -path "$(dirname "$PWD")|@vlib|@vmodules" run .
```

Initialize one tracker at application startup, call `record` when the site
wants to count an event, and serve `stats_html` from the desired route:

```v
mut tracker := traffic.new(traffic.Config{
	conninfo: os.getenv('SITE_DB_CONNINFO')
	site_id: 'example.org'
})!

tracker.record(traffic.Request{
	url: ctx.req.url
	referer: ctx.get_header(.referer) or { '' }
	user_agent: ctx.req.header.get(.user_agent) or { '' }
	country: ctx.get_custom_header('CF-IPCountry') or { '' }
})!

html := tracker.stats_html(ctx.req.url, traffic.PageConfig{
	site_name: 'Example'
	stats_path: '/traffic'
})
```

Use `traffic.is_bot_request` before choosing cookie/session behavior; `record`
performs the same classification before storing the event.

The `day=YYYY-MM-DD` query parameter selects the day used by the hourly chart,
top human referrals and top human referrer URLs. Without it, these sections
show today's visits. Set `PGTZ=UTC` so PostgreSQL groups visits by UTC day,
as indicated on the dashboard. Summary totals and country rankings cover all
time. The daily chart defaults to the last 30 days; use the **Last 7 days** and
**Last 30 days** links to switch its range (`days=7` or `days=30`). The range is
preserved when selecting a day or viewing its hours.

## Referrer normalization

Web referrer URLs are stored without `http://`, `https://`, leading `www.` or
trailing slashes, so `http://www.vinix-os.org/` and `https://vinix-os.org` both
count as `vinix-os.org`. Paths and query strings are preserved. Hostname totals
also omit leading `www.`. The dashboard adds HTTPS to web links when rendering
them; other schemes, such as `android-app://`, are retained.

After deploying the updated tracker, back up your database and normalize the
historical events for each site with the included, repeatable migration:

```sh
psql "$SITE_DB_CONNINFO" -v ON_ERROR_STOP=1 -v site_id=vinix -f normalize_referrers.sql
```

This updates only referrer fields for the selected site. Each visit keeps its
timestamp, country, user-agent and bot classification.

## Day notes

A day can carry a short comment, e.g. to explain a spike. A noted day is marked
above its bar in the daily chart, the comment appears in the bar's tooltip, and
all comments on the charted days are listed under the chart.

Notes are read-only until the tracker that serves the page is given a
`notes_key`. The page then shows a note form for the selected day: click a bar,
type the comment, enter the key and save. Saving an empty note removes it. The
form posts `day`, `note` and `key` to `stats_path`, so the site needs a POST
route there that hands them to `save_day_note`:

```v
mut tracker := traffic.new(traffic.Config{
	conninfo: os.getenv('SITE_DB_CONNINFO')
	site_id: 'example.org'
	notes_key: os.getenv('SITE_NOTES_KEY')
})!

@['/traffic'; post]
pub fn (mut app App) save_traffic_note(mut ctx Context) veb.Result {
	day := ctx.form['day']
	app.tracker.save_day_note(day, ctx.form['note'], ctx.form['key']) or {
		return ctx.request_error('Could not save the note: ${err}\n')
	}
	range_query := if ctx.form['days'] == '7' { '&days=7' } else { '' }
	return ctx.redirect('/traffic?day=${day}${range_query}#traffic-hourly', typ: .see_other)
}
```

`save_day_note` saves nothing unless the key matches, so the route is safe to
expose even where the statistics page itself is not secret. Use a long random
key (`openssl rand -hex 24`) and keep it out of the repository. Notes live in
the `traffic_day_notes` table, one per site and day.
