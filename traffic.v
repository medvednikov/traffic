// Module traffic provides per-site visit recording and a self-contained
// statistics dashboard backed by PostgreSQL.
module traffic

import crypto.subtle
import db.pg
import medvednikov.botdetect
import net.urllib
import strings
import time

const stats_days_to_show = 30
const stats_referrals_to_show = 10
const stats_referral_urls_to_show = 30
const stats_countries_to_show = 20
const stats_referral_url_max_len = 90
const day_note_max_len = 200
const default_stats_template = $embed_file('stats.html').to_string()
const default_stats_css = $embed_file('stats.css').to_string()

@[table: 'visits']
struct Visit {
	id           int @[primary; sql: serial]
	site         string
	visited_at   string
	referral     string
	referral_url string
	user_agent   string
	country      string
	is_bot       bool
}

struct ReferralCount {
	name   string
	visits int
}

struct CountryCount {
	code   string
	visits int
}

// StatsData contains the small, already-aggregated result set needed to render
// the dashboard. Keeping raw events in PostgreSQL avoids making the dashboard
// decode and process every historical visit on each request.
struct StatsData {
	total_human          int
	last_30_human        int
	total_bots           int
	last_30_bots         int
	selected_human       int
	selected_bots        int
	daily_human          map[string]int
	hourly_human         []int
	referrals            []ReferralCount
	referral_urls        []ReferralCount
	countries            []CountryCount
	// Comments on days, keyed by YYYY-MM-DD: the charted days and the selected one.
	day_notes            map[string]string
}

// Config selects the database and namespace used by one site. site_id must be
// stable: it separates one site's reports from every other site's reports.
pub struct Config {
	pub:
		conninfo string
		site_id  string
		// notes_key lets the statistics page comment on days, e.g. to explain a
		// spike: the page then shows a note form, and save_day_note accepts a
		// note submitted with this key. Left empty, notes are read-only.
		notes_key string
}

// Request contains only data intentionally retained for a traffic event. No IP
// address is accepted or stored.
pub struct Request {
	pub:
		url        string
		referer    string
		user_agent string
		country    string
}

// PageConfig lets each site put its own name, page title and route on the
// otherwise shared statistics page. Values are escaped before rendering.
pub struct PageConfig {
	pub:
		site_name string = 'Traffic'
		page_title string = 'Traffic statistics'
		home_url string = '/'
		stats_path string = '/traffic'
}

pub struct Tracker {
mut:
	db        pg.DB
	site_id   string
	notes_key string
}

// new connects to PostgreSQL and makes the shared visits table compatible with
// the tracker. Existing un-namespaced rows are assigned to the vinix site for
// backward compatibility with the original Vinix deployment.
pub fn new(config Config) !&Tracker {
	if config.conninfo == '' {
		return error('traffic database connection string is required')
	}
	if config.site_id.trim_space() == '' {
		return error('traffic site_id is required')
	}
	mut db := pg.connect_with_conninfo(config.conninfo, pg.PoolConfig{})!
	db.exec("CREATE TABLE IF NOT EXISTS visits (id BIGSERIAL PRIMARY KEY, site TEXT NOT NULL DEFAULT 'vinix', visited_at TIMESTAMPTZ NOT NULL, referral TEXT NOT NULL, referral_url TEXT NOT NULL DEFAULT '', user_agent TEXT NOT NULL DEFAULT '', country TEXT NOT NULL, is_bot BOOLEAN NOT NULL DEFAULT false)")!
	db.exec("ALTER TABLE visits ADD COLUMN IF NOT EXISTS site TEXT NOT NULL DEFAULT 'vinix'")!
	db.exec("ALTER TABLE visits ADD COLUMN IF NOT EXISTS referral_url TEXT NOT NULL DEFAULT ''")!
	db.exec("ALTER TABLE visits ADD COLUMN IF NOT EXISTS user_agent TEXT NOT NULL DEFAULT ''")!
	db.exec('CREATE INDEX IF NOT EXISTS visits_site_visited_at_idx ON visits (site, visited_at)')!
	db.exec('CREATE TABLE IF NOT EXISTS traffic_day_notes (site TEXT NOT NULL, day DATE NOT NULL, note TEXT NOT NULL, PRIMARY KEY (site, day))')!
	return &Tracker{
		db: *db
		site_id: config.site_id
		notes_key: config.notes_key
	}
}

// is_bot_request classifies a request without retaining its address.
pub fn is_bot_request(user_agent string, url string) bool {
	return botdetect.ua_is_bot(user_agent) || botdetect.url_is_requested_by_bot(url)
}

// record stores one traffic event in the configured site's namespace.
pub fn (mut tracker Tracker) record(request Request) ! {
	visit := Visit{
		site: tracker.site_id
		visited_at: time.now().format_rfc3339()
		referral: referral_host(request.referer)
		referral_url: normalize_referrer_url(request.referer)
		user_agent: request.user_agent
		country: country_code(request.country)
		is_bot: is_bot_request(request.user_agent, request.url)
	}
	sql tracker.db {
		insert visit into Visit
	}!
}

// save_day_note stores the comment that the statistics page's note form
// submitted for one day, replacing any earlier one. An empty note removes the
// comment. Nothing is saved unless key matches the configured notes_key.
pub fn (mut tracker Tracker) save_day_note(day string, note string, key string) ! {
	if tracker.notes_key == '' {
		return error('day notes are read-only: no notes_key is configured')
	}
	if subtle.constant_time_compare(key.bytes(), tracker.notes_key.bytes()) != 1 {
		return error('wrong notes key')
	}
	tracker.set_day_note(day, note)!
}

fn (mut tracker Tracker) set_day_note(day string, note string) ! {
	if !is_day_key(day) {
		return error('day must be a YYYY-MM-DD date')
	}
	text := clean_day_note(note)
	if text == '' {
		tracker.db.exec_param2('DELETE FROM traffic_day_notes WHERE site = \$1 AND day = \$2::date', tracker.site_id, day)!
		return
	}
	tracker.db.exec_param_many('INSERT INTO traffic_day_notes (site, day, note) VALUES (\$1, \$2::date, \$3) ON CONFLICT (site, day) DO UPDATE SET note = EXCLUDED.note', [tracker.site_id, day, text])!
}

// stats_html returns a complete, self-contained HTML page for the requested
// route (including optional day=YYYY-MM-DD and days=7|30 query parameters).
pub fn (mut tracker Tracker) stats_html(url string, config PageConfig) string {
	requested_day := requested_stats_day(url)
	selected_day := if is_day_key(requested_day) { requested_day } else { day_key(time.now()) }
	stats := tracker.stats_data(selected_day) or {
		eprintln('Could not load traffic statistics: ${err}')
		StatsData{
			daily_human:  map[string]int{}
			hourly_human: []int{len: 24}
			day_notes:    map[string]string{}
		}
	}
	return render_aggregated_stats(stats, selected_day, config, tracker.notes_key != '', requested_stats_days(url))
}

fn (mut tracker Tracker) stats_data(selected_day string) !StatsData {
	summary := tracker.db.exec_param2("SELECT COUNT(*) FILTER (WHERE NOT is_bot), COUNT(*) FILTER (WHERE NOT is_bot AND visited_at >= CURRENT_DATE - 29), COUNT(*) FILTER (WHERE is_bot), COUNT(*) FILTER (WHERE is_bot AND visited_at >= CURRENT_DATE - 29), COUNT(*) FILTER (WHERE NOT is_bot AND visited_at::date = \$2::date), COUNT(*) FILTER (WHERE is_bot AND visited_at::date = \$2::date) FROM visits WHERE site = \$1", tracker.site_id, selected_day)!
	daily_rows := tracker.db.exec_param("SELECT to_char(visited_at, 'YYYY-MM-DD'), COUNT(*) FROM visits WHERE site = \$1 AND NOT is_bot AND visited_at >= CURRENT_DATE - 29 GROUP BY 1", tracker.site_id)!
	hourly_rows := tracker.db.exec_param2("SELECT EXTRACT(HOUR FROM visited_at)::int, COUNT(*) FROM visits WHERE site = \$1 AND NOT is_bot AND visited_at::date = \$2::date GROUP BY 1", tracker.site_id, selected_day)!
	referral_rows := tracker.db.exec_param2("SELECT referral, COUNT(*) FROM visits WHERE site = \$1 AND NOT is_bot AND visited_at::date = \$2::date GROUP BY 1 ORDER BY 2 DESC, 1 LIMIT 10", tracker.site_id, selected_day)!
	referral_url_rows := tracker.db.exec_param2("SELECT referral_url, COUNT(*) FROM visits WHERE site = \$1 AND NOT is_bot AND visited_at::date = \$2::date AND referral_url <> '' GROUP BY 1 ORDER BY 2 DESC, 1 LIMIT 30", tracker.site_id, selected_day)!
	country_rows := tracker.db.exec_param("SELECT country, COUNT(*) FROM visits WHERE site = \$1 AND NOT is_bot GROUP BY 1 ORDER BY 2 DESC, 1 LIMIT 20", tracker.site_id)!
	note_rows := tracker.db.exec_param2("SELECT to_char(day, 'YYYY-MM-DD'), note FROM traffic_day_notes WHERE site = \$1 AND (day >= CURRENT_DATE - 29 OR day = \$2::date)", tracker.site_id, selected_day)!

	mut daily_human := map[string]int{}
	for row in daily_rows {
		daily_human[row.val(0)] = row.val(1).int()
	}
	mut hourly_human := []int{len: 24}
	for row in hourly_rows {
		hour := row.val(0).int()
		if hour >= 0 && hour < hourly_human.len {
			hourly_human[hour] = row.val(1).int()
		}
	}
	mut referrals := []ReferralCount{cap: referral_rows.len}
	for row in referral_rows {
		referrals << ReferralCount{ name: row.val(0), visits: row.val(1).int() }
	}
	mut referral_urls := []ReferralCount{cap: referral_url_rows.len}
	for row in referral_url_rows {
		referral_urls << ReferralCount{ name: row.val(0), visits: row.val(1).int() }
	}
	mut countries := []CountryCount{cap: country_rows.len}
	for row in country_rows {
		countries << CountryCount{ code: row.val(0), visits: row.val(1).int() }
	}
	mut day_notes := map[string]string{}
	for row in note_rows {
		day_notes[row.val(0)] = row.val(1)
	}
	return StatsData{
		total_human:    summary[0].val(0).int()
		last_30_human:  summary[0].val(1).int()
		total_bots:     summary[0].val(2).int()
		last_30_bots:   summary[0].val(3).int()
		selected_human: summary[0].val(4).int()
		selected_bots:  summary[0].val(5).int()
		daily_human:    daily_human
		hourly_human:   hourly_human
		referrals:      referrals
		referral_urls:  referral_urls
		countries:      countries
		day_notes:      day_notes
	}
}

fn stats_template_for_range(selected_day string, stats_path string, daily_days int) string {
	mut links := strings.new_builder(256)
	for days in [7, 30] {
		current := if days == daily_days { ' aria-current="true"' } else { '' }
		links.write_string('<a href="${escape_html(stats_path)}?day=${escape_html(selected_day)}&amp;days=${days}#traffic-daily"${current}>Last ${days} days</a>')
	}
	return default_stats_template.replace('{{daily_range}}', '<nav class="traffic-range-picker" aria-label="Daily chart range">${links.str()}</nav>').replace('{{daily_days}}', daily_days.str())
}

fn render_stats(visits []Visit, selected_day string, config PageConfig) string {
	mut human_visits := []Visit{}
	mut bot_visits := []Visit{}
	for visit in visits {
		if visit.is_bot { bot_visits << visit } else { human_visits << visit }
	}

	mut daily_visits := map[string]int{}
	mut referrals := map[string]int{}
	mut referral_urls := map[string]int{}
	mut countries := map[string]int{}
	mut hourly_visits := []int{len: 24}
	mut selected_day_humans := 0
	mut selected_day_bots := 0
	for visit in human_visits {
		recorded_day := visit_day(visit.visited_at)
		daily_visits[recorded_day]++
		countries[visit.country]++
		if recorded_day == selected_day {
			referrals[visit.referral]++
			if visit.referral_url != '' { referral_urls[visit.referral_url]++ }
			selected_day_humans++
			hour := visit_hour(visit.visited_at)
			if hour >= 0 { hourly_visits[hour]++ }
		}
	}
	for visit in bot_visits {
		if visit_day(visit.visited_at) == selected_day { selected_day_bots++ }
	}

	mut chart := strings.new_builder(4096)
	mut total_last_30_days := 0
	mut bots_last_30_days := 0
	mut highest_day := 1
	now := time.now()
	for offset in 0 .. stats_days_to_show {
		day := day_key(now.add_days(offset - stats_days_to_show + 1))
		count := daily_visits[day]
		total_last_30_days += count
		if count > highest_day { highest_day = count }
	}
	for visit in bot_visits {
		if visit_day(visit.visited_at) >= day_key(now.add_days(-stats_days_to_show + 1)) { bots_last_30_days++ }
	}
	stats_path := escape_html(config.stats_path)
	for offset in 0 .. stats_days_to_show {
		day := day_key(now.add_days(offset - stats_days_to_show + 1))
		count := daily_visits[day]
		height := count * 100 / highest_day
		active_class := if day == selected_day { ' is-selected' } else { '' }
		chart.write_string('<li class="traffic-chart-day${active_class}"><a href="${stats_path}?day=${day}#traffic-hourly" title="${day}: ${count} visit${plural_suffix(count)}" aria-label="Show ${day} by hour"><span class="traffic-chart-bar" style="height: ${height}%"><span class="traffic-chart-tooltip">${day}: ${count} visit${plural_suffix(count)}</span></span><span class="traffic-chart-label">${day[5..]}</span></a></li>')
	}

	mut highest_hour := 1
	for count in hourly_visits { if count > highest_hour { highest_hour = count } }
	mut hourly_chart := strings.new_builder(4096)
	for hour in 0 .. 24 {
		count := hourly_visits[hour]
		height := count * 100 / highest_hour
		label := if hour < 10 { '0${hour}' } else { hour.str() }
		hourly_chart.write_string('<li class="traffic-chart-day" title="${selected_day} ${label}:00 UTC: ${count} human visit${plural_suffix(count)}"><span class="traffic-chart-bar" style="height: ${height}%"><span class="traffic-chart-tooltip">${label}:00 UTC: ${count} human visit${plural_suffix(count)}</span></span><span class="traffic-chart-label">${label}</span></li>')
	}

	referral_rows := ranked_counts(referrals)
	mut referral_table := strings.new_builder(2048)
	if referral_rows.len == 0 {
		referral_table.write_string('<p class="traffic-empty">No human visits have been recorded for this day.</p>')
	} else {
		referral_table.write_string('<div class="traffic-table-wrap"><table><thead><tr><th>Referral</th><th>Visits</th></tr></thead><tbody>')
		for index, referral in referral_rows {
			if index == stats_referrals_to_show { break }
			referral_table.write_string('<tr><td>${escape_html(referral.name)}</td><td>${referral.visits}</td></tr>')
		}
		referral_table.write_string('</tbody></table></div>')
	}

	referral_url_rows := ranked_counts(referral_urls)
	mut referral_url_table := strings.new_builder(4096)
	if referral_url_rows.len == 0 {
		referral_url_table.write_string('<p class="traffic-empty">No human referrer URLs have been recorded for this day.</p>')
	} else {
		referral_url_table.write_string('<div class="traffic-table-wrap"><table><thead><tr><th>#</th><th>Referrer URL</th><th>Visits</th></tr></thead><tbody>')
		for index, referral in referral_url_rows {
			if index == stats_referral_urls_to_show { break }
			url := escape_html(referral.name)
			href := escape_html(referrer_href(referral.name))
			label := escape_html(truncate(referral.name, stats_referral_url_max_len))
			referral_url_table.write_string('<tr><td class="traffic-rank">${index + 1}</td><td class="traffic-referral-url"><a href="${href}" title="${url}" rel="nofollow noreferrer noopener" target="_blank">${label}</a></td><td>${referral.visits}</td></tr>')
		}
		referral_url_table.write_string('</tbody></table></div>')
	}

	mut country_rows := []CountryCount{}
	for code, count in countries { country_rows << CountryCount{ code: code, visits: count } }
	country_rows.sort(a.visits > b.visits)
	mut country_table := strings.new_builder(2048)
	if country_rows.len == 0 {
		country_table.write_string('<p class="traffic-empty">No visits have been recorded yet.</p>')
	} else {
		country_table.write_string('<div class="traffic-table-wrap"><table><thead><tr><th>Country</th><th>Visits</th></tr></thead><tbody>')
		for index, country in country_rows {
			if index == stats_countries_to_show { break }
			country_table.write_string('<tr><td><span class="traffic-country-flag" aria-hidden="true">${country_flag(country.code)}</span><span>${escape_html(country_label(country.code))}</span></td><td>${country.visits}</td></tr>')
		}
		country_table.write_string('</tbody></table></div>')
	}

	return stats_template_for_range(selected_day, config.stats_path, stats_days_to_show).replace('{{page_title}}', escape_html(config.page_title)).replace('{{site_name}}', escape_html(config.site_name)).replace('{{home_url}}', escape_html(config.home_url)).replace('{{stats_path}}', stats_path).replace('{{page_css}}', default_stats_css).replace('{{total_visits}}', human_visits.len.str()).replace('{{visits_last_30_days}}', total_last_30_days.str()).replace('{{total_bot_visits}}', bot_visits.len.str()).replace('{{bot_visits_last_30_days}}', bots_last_30_days.str()).replace('{{daily_chart}}', chart.str()).replace('{{daily_notes}}', '').replace('{{selected_day}}', selected_day).replace('{{selected_day_human_visits}}', selected_day_humans.str()).replace('{{selected_day_bot_visits}}', selected_day_bots.str()).replace('{{selected_day_note}}', '').replace('{{hourly_chart}}', hourly_chart.str()).replace('{{referral_table}}', referral_table.str()).replace('{{referral_url_table}}', referral_url_table.str()).replace('{{country_table}}', country_table.str())
}

fn render_aggregated_stats(stats StatsData, selected_day string, config PageConfig, notes_editable bool, daily_days int) string {
	mut chart := strings.new_builder(4096)
	mut highest_day := 1
	now := time.now()
	for offset in 0 .. daily_days {
		day := day_key(now.add_days(offset - daily_days + 1))
		if stats.daily_human[day] > highest_day { highest_day = stats.daily_human[day] }
	}
	stats_path := escape_html(config.stats_path)
	range_query := if daily_days == 7 { '&amp;days=7' } else { '' }
	// A noted day is marked above its bar and explained in its tooltip. The same
	// notes are listed under the chart, where they can be read without hovering.
	mut notes_list := strings.new_builder(1024)
	for offset in 0 .. daily_days {
		day := day_key(now.add_days(offset - daily_days + 1))
		count := stats.daily_human[day]
		height := count * 100 / highest_day
		active_class := if day == selected_day { ' is-selected' } else { '' }
		note := escape_html(stats.day_notes[day])
		has_note := note != ''
		note_class := if has_note { ' has-note' } else { '' }
		note_title := if has_note { ' — ${note}' } else { '' }
		note_mark := if has_note { '<span class="traffic-chart-note-mark"></span>' } else { '' }
		note_tooltip := if has_note { '<span class="traffic-chart-tooltip-note">${note}</span>' } else { '' }
		chart.write_string('<li class="traffic-chart-day${active_class}${note_class}"><a href="${stats_path}?day=${day}${range_query}#traffic-hourly" title="${day}: ${count} visit${plural_suffix(count)}${note_title}" aria-label="Show ${day} by hour${note_title}"><span class="traffic-chart-bar" style="height: ${height}%">${note_mark}<span class="traffic-chart-tooltip">${day}: ${count} visit${plural_suffix(count)}${note_tooltip}</span></span><span class="traffic-chart-label">${day[5..]}</span></a></li>')
		if has_note {
			notes_list.write_string('<li><a href="${stats_path}?day=${day}${range_query}#traffic-hourly">${day}</a><span>${note}</span></li>')
		}
	}
	daily_notes := if notes_list.len == 0 { '' } else { '<ul class="traffic-notes" aria-label="Notes on days">${notes_list.str()}</ul>' }

	selected_note := escape_html(stats.day_notes[selected_day])
	selected_day_note := if notes_editable {
		'<form class="traffic-note-form" action="${stats_path}" method="post"><input type="hidden" name="day" value="${selected_day}" /><input type="hidden" name="days" value="${daily_days}" /><label for="traffic-note">Note</label><input id="traffic-note" name="note" type="text" maxlength="${day_note_max_len}" value="${selected_note}" placeholder="What happened on ${selected_day}?" autocomplete="off" /><label for="traffic-note-key">Key</label><input id="traffic-note-key" name="key" type="password" autocomplete="current-password" required /><button type="submit">Save note</button></form>'
	} else if selected_note != '' {
		'<p class="traffic-day-note">${selected_note}</p>'
	} else {
		''
	}

	mut highest_hour := 1
	for count in stats.hourly_human { if count > highest_hour { highest_hour = count } }
	mut hourly_chart := strings.new_builder(4096)
	for hour in 0 .. 24 {
		count := stats.hourly_human[hour]
		height := count * 100 / highest_hour
		label := if hour < 10 { '0${hour}' } else { hour.str() }
		hourly_chart.write_string('<li class="traffic-chart-day" title="${selected_day} ${label}:00 UTC: ${count} human visit${plural_suffix(count)}"><span class="traffic-chart-bar" style="height: ${height}%"><span class="traffic-chart-tooltip">${label}:00 UTC: ${count} human visit${plural_suffix(count)}</span></span><span class="traffic-chart-label">${label}</span></li>')
	}

	mut referral_table := strings.new_builder(2048)
	if stats.referrals.len == 0 {
		referral_table.write_string('<p class="traffic-empty">No human visits have been recorded for this day.</p>')
	} else {
		referral_table.write_string('<div class="traffic-table-wrap"><table><thead><tr><th>Referral</th><th>Visits</th></tr></thead><tbody>')
		for referral in stats.referrals {
			referral_table.write_string('<tr><td>${escape_html(referral.name)}</td><td>${referral.visits}</td></tr>')
		}
		referral_table.write_string('</tbody></table></div>')
	}

	mut referral_url_table := strings.new_builder(4096)
	if stats.referral_urls.len == 0 {
		referral_url_table.write_string('<p class="traffic-empty">No human referrer URLs have been recorded for this day.</p>')
	} else {
		referral_url_table.write_string('<div class="traffic-table-wrap"><table><thead><tr><th>#</th><th>Referrer URL</th><th>Visits</th></tr></thead><tbody>')
		for index, referral in stats.referral_urls {
			url := escape_html(referral.name)
			href := escape_html(referrer_href(referral.name))
			label := escape_html(truncate(referral.name, stats_referral_url_max_len))
			referral_url_table.write_string('<tr><td class="traffic-rank">${index + 1}</td><td class="traffic-referral-url"><a href="${href}" title="${url}" rel="nofollow noreferrer noopener" target="_blank">${label}</a></td><td>${referral.visits}</td></tr>')
		}
		referral_url_table.write_string('</tbody></table></div>')
	}

	mut country_table := strings.new_builder(2048)
	if stats.countries.len == 0 {
		country_table.write_string('<p class="traffic-empty">No visits have been recorded yet.</p>')
	} else {
		country_table.write_string('<div class="traffic-table-wrap"><table><thead><tr><th>Country</th><th>Visits</th></tr></thead><tbody>')
		for country in stats.countries {
			country_table.write_string('<tr><td><span class="traffic-country-flag" aria-hidden="true">${country_flag(country.code)}</span><span>${escape_html(country_label(country.code))}</span></td><td>${country.visits}</td></tr>')
		}
		country_table.write_string('</tbody></table></div>')
	}

	return stats_template_for_range(selected_day, config.stats_path, daily_days).replace('{{page_title}}', escape_html(config.page_title)).replace('{{site_name}}', escape_html(config.site_name)).replace('{{home_url}}', escape_html(config.home_url)).replace('{{stats_path}}', stats_path).replace('{{page_css}}', default_stats_css).replace('{{total_visits}}', stats.total_human.str()).replace('{{visits_last_30_days}}', stats.last_30_human.str()).replace('{{total_bot_visits}}', stats.total_bots.str()).replace('{{bot_visits_last_30_days}}', stats.last_30_bots.str()).replace('{{daily_chart}}', chart.str()).replace('{{daily_notes}}', daily_notes).replace('{{selected_day}}', selected_day).replace('{{selected_day_human_visits}}', stats.selected_human.str()).replace('{{selected_day_bot_visits}}', stats.selected_bots.str()).replace('{{selected_day_note}}', selected_day_note).replace('{{hourly_chart}}', hourly_chart.str()).replace('{{referral_table}}', referral_table.str()).replace('{{referral_url_table}}', referral_url_table.str()).replace('{{country_table}}', country_table.str())
}

fn ranked_counts(counts map[string]int) []ReferralCount {
	mut rows := []ReferralCount{cap: counts.len}
	for name, count in counts { rows << ReferralCount{ name: name, visits: count } }
	rows.sort(a.visits > b.visits)
	return rows
}

fn truncate(value string, max_len int) string {
	runes := value.runes()
	return if runes.len <= max_len { value } else { runes[..max_len].string() + '…' }
}

// clean_day_note keeps a note to one bounded line: it is drawn in a chart
// tooltip and as a single list entry.
fn clean_day_note(note string) string {
	// fields() does not split on every control character, e.g. a carriage return.
	spaced := note.runes().map(if it < ` ` || it == 0x7f { ` ` } else { it }).string()
	runes := spaced.fields().join(' ').runes()
	return if runes.len <= day_note_max_len { runes.string() } else { runes[..day_note_max_len].string().trim_space() }
}

fn day_key(value time.Time) string { return value.format_rfc3339()[..10] }
fn visit_day(visited_at string) string { return if visited_at.len >= 10 { visited_at[..10] } else { '' } }

fn visit_hour(visited_at string) int {
	if visited_at.len < 13 || (visited_at[10] != `T` && visited_at[10] != ` `) || visited_at[11] < `0` || visited_at[11] > `9` || visited_at[12] < `0` || visited_at[12] > `9` { return -1 }
	hour := int(visited_at[11] - `0`) * 10 + int(visited_at[12] - `0`)
	return if hour < 24 { hour } else { -1 }
}

fn is_day_key(value string) bool {
	if value.len != 10 || value[4] != `-` || value[7] != `-` { return false }
	for index in [0, 1, 2, 3, 5, 6, 8, 9] {
		if value[index] < `0` || value[index] > `9` { return false }
	}
	return true
}

fn requested_stats_day(url string) string {
	parsed_url := urllib.parse(url) or { return '' }
	return parsed_url.query().get('day') or { '' }
}

fn requested_stats_days(url string) int {
	parsed_url := urllib.parse(url) or { return stats_days_to_show }
	days := parsed_url.query().get('days') or { '' }
	return if days == '7' { 7 } else { stats_days_to_show }
}

fn referral_host(referer string) string {
	if referer == '' { return 'Direct / unknown' }
	url := urllib.parse(referer) or { return 'Direct / unknown' }
	host := url.hostname().to_lower().trim_string_left('www.')
	return if host == '' { 'Direct / unknown' } else { host }
}

// Keep this transformation in sync with normalize_referrers.sql, which applies
// the same rules to historical events. Paths and queries remain distinct.
fn normalize_referrer_url(referer string) string {
	mut url := referer.trim_space()
	for prefix in ['https://', 'http://', '//'] {
		if url.to_lower().starts_with(prefix) {
			url = url[prefix.len..]
			break
		}
	}
	if url.to_lower().starts_with('www.') { url = url[4..] }
	return url.trim_right('/')
}

// Stored web referrers have no scheme. Restore HTTPS for their clickable links;
// keep explicit non-web schemes, such as Android app referrers.
fn referrer_href(referrer string) string {
	url := urllib.parse(referrer) or { return 'https://${referrer}' }
	return if url.scheme != '' && referrer.to_lower().starts_with('${url.scheme}://') {
		referrer
	} else {
		'https://${referrer}'
	}
}

fn country_code(value string) string {
	code := value.trim_space().to_upper_ascii()
	if code.len != 2 || code == 'XX' || code[0] < `A` || code[0] > `Z` || code[1] < `A` || code[1] > `Z` { return 'Unknown' }
	return code
}

fn country_flag(code string) string {
	if code.len != 2 || code == 'Unknown' { return '🏳️' }
	return rune(0x1f1e6 + int(code[0] - `A`)).str() + rune(0x1f1e6 + int(code[1] - `A`)).str()
}

fn country_label(code string) string {
	return match code {
		'US' { 'United States' }
		'RU' { 'Russia' }
		'GB' { 'United Kingdom' }
		'DE' { 'Germany' }
		'FR' { 'France' }
		'CA' { 'Canada' }
		'NL' { 'Netherlands' }
		'PL' { 'Poland' }
		'UA' { 'Ukraine' }
		'CN' { 'China' }
		'JP' { 'Japan' }
		'IN' { 'India' }
		'BR' { 'Brazil' }
		'AU' { 'Australia' }
		'Unknown' { 'Unknown' }
		else { code }
	}
}

fn plural_suffix(count int) string { return if count == 1 { '' } else { 's' } }
fn escape_html(value string) string { return value.replace('&', '&amp;').replace('<', '&lt;').replace('>', '&gt;').replace('"', '&quot;').replace("'", '&#39;') }
