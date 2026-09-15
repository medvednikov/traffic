// Module traffic provides per-site visit recording and a self-contained
// statistics dashboard backed by PostgreSQL.
module traffic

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

// Config selects the database and namespace used by one site. site_id must be
// stable: it separates one site's reports from every other site's reports.
pub struct Config {
	pub:
		conninfo string
		site_id  string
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
	db      pg.DB
	site_id string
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
	return &Tracker{
		db: *db
		site_id: config.site_id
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
		referral_url: request.referer
		user_agent: request.user_agent
		country: country_code(request.country)
		is_bot: is_bot_request(request.user_agent, request.url)
	}
	sql tracker.db {
		insert visit into Visit
	}!
}

// stats_html returns a complete, self-contained HTML page for the requested
// route (including an optional ?day=YYYY-MM-DD query parameter).
pub fn (mut tracker Tracker) stats_html(url string, config PageConfig) string {
	requested_day := requested_stats_day(url)
	selected_day := if is_day_key(requested_day) { requested_day } else { day_key(time.now()) }
	visits := tracker.visits() or {
		eprintln('Could not load traffic statistics: ${err}')
		[]Visit{}
	}
	return render_stats(visits, selected_day, config)
}

fn (mut tracker Tracker) visits() ![]Visit {
	return sql tracker.db {
		select from Visit where site == tracker.site_id
	}!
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
		referrals[visit.referral]++
		if visit.referral_url != '' { referral_urls[visit.referral_url]++ }
		countries[visit.country]++
		if recorded_day == selected_day {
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
		referral_table.write_string('<p class="traffic-empty">No visits have been recorded yet.</p>')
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
		referral_url_table.write_string('<p class="traffic-empty">No referrer URLs have been recorded yet.</p>')
	} else {
		referral_url_table.write_string('<div class="traffic-table-wrap"><table><thead><tr><th>#</th><th>Referrer URL</th><th>Visits</th></tr></thead><tbody>')
		for index, referral in referral_url_rows {
			if index == stats_referral_urls_to_show { break }
			url := escape_html(referral.name)
			label := escape_html(truncate(referral.name, stats_referral_url_max_len))
			referral_url_table.write_string('<tr><td class="traffic-rank">${index + 1}</td><td class="traffic-referral-url"><a href="${url}" title="${url}" rel="nofollow noreferrer noopener" target="_blank">${label}</a></td><td>${referral.visits}</td></tr>')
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

	return default_stats_template.replace('{{page_title}}', escape_html(config.page_title)).replace('{{site_name}}', escape_html(config.site_name)).replace('{{home_url}}', escape_html(config.home_url)).replace('{{stats_path}}', stats_path).replace('{{page_css}}', default_stats_css).replace('{{total_visits}}', human_visits.len.str()).replace('{{visits_last_30_days}}', total_last_30_days.str()).replace('{{total_bot_visits}}', bot_visits.len.str()).replace('{{bot_visits_last_30_days}}', bots_last_30_days.str()).replace('{{daily_chart}}', chart.str()).replace('{{selected_day}}', selected_day).replace('{{selected_day_human_visits}}', selected_day_humans.str()).replace('{{selected_day_bot_visits}}', selected_day_bots.str()).replace('{{hourly_chart}}', hourly_chart.str()).replace('{{referral_table}}', referral_table.str()).replace('{{referral_url_table}}', referral_url_table.str()).replace('{{country_table}}', country_table.str())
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

fn referral_host(referer string) string {
	if referer == '' { return 'Direct / unknown' }
	url := urllib.parse(referer) or { return 'Direct / unknown' }
	host := url.hostname().to_lower()
	return if host == '' { 'Direct / unknown' } else { host }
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
