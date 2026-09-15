# Traffic

`traffic` is a reusable V module that records privacy-conscious visit events in
PostgreSQL and renders a complete, self-contained traffic dashboard. Events are
partitioned by `site_id`, so multiple sites may safely share the same database.
It stores timestamps, referrer host and URL, user-agent, country code and bot
classification; it never accepts or stores IP addresses.

Install its bot classifier dependency once with `v install medvednikov.botdetect`.

## Use from a sibling checkout

With this module at `~/code/traffic`, compile a V site with its parent folder
on V's lookup path:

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
