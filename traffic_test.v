module traffic

import os
import time

fn test_referral_host_keeps_only_the_hostname() {
	assert referral_host('https://News.YCombinator.com/item?id=1') == 'news.ycombinator.com'
	assert referral_host('http://www.vinix-os.org/') == 'vinix-os.org'
	assert referral_host('HTTPS://WWW.vinix-os.org') == 'vinix-os.org'
	assert referral_host('not a URL') == 'Direct / unknown'
	assert referral_host('') == 'Direct / unknown'
}

fn test_referrer_urls_are_normalized_without_losing_paths_or_queries() {
	for url in ['http://vinix-os.org/', 'http://vinix-os.org', 'https://vinix-os.org/',
		'https://www.vinix-os.org/', 'HTTP://WWW.vinix-os.org///', '//www.vinix-os.org/',
		'vinix-os.org', ' www.vinix-os.org/ '] {
		assert normalize_referrer_url(url) == 'vinix-os.org'
	}
	assert normalize_referrer_url('https://www.example.com/Some/Page/') == 'example.com/Some/Page'
	assert normalize_referrer_url('https://www.example.com/?q=https://www.other.com/&x=1') == 'example.com/?q=https://www.other.com/&x=1'
	assert normalize_referrer_url('android-app://com.twitter.android/') == 'android-app://com.twitter.android'
	assert normalize_referrer_url('https://news.www.example.com/') == 'news.www.example.com'
	assert normalize_referrer_url('') == ''
	assert referrer_href('vinix-os.org') == 'https://vinix-os.org'
	assert referrer_href('example.com/?q=https://other.com/') == 'https://example.com/?q=https://other.com/'
	assert referrer_href('android-app://com.twitter.android') == 'android-app://com.twitter.android'
}

fn test_record_stores_normalized_referrers_and_merges_their_counts() {
	conninfo := os.getenv('TRAFFIC_TEST_CONNINFO')
	if conninfo == '' { return }
	site := 'normalized-referrers-test-${time.now().unix_micro()}'
	mut tracker := new(Config{ conninfo: conninfo, site_id: site })!
	defer {
		tracker.db.exec_param('DELETE FROM visits WHERE site = \$1', site) or {}
	}
	for url in ['http://vinix-os.org/', 'http://vinix-os.org', 'https://www.vinix-os.org/'] {
		tracker.record(Request{ url: '/', referer: url, user_agent: 'Mozilla/5.0' })!
	}
	rows := tracker.db.exec_param('SELECT referral, referral_url, COUNT(*) FROM visits WHERE site = \$1 GROUP BY 1, 2', site)!
	assert rows.len == 1
	assert rows[0].val(0) == 'vinix-os.org'
	assert rows[0].val(1) == 'vinix-os.org'
	assert rows[0].val(2) == '3'
	day := day_key(time.now())
	stats := tracker.stats_data(day)!
	assert stats.referrals == [ReferralCount{ name: 'vinix-os.org', visits: 3 }]
	assert stats.referral_urls == [ReferralCount{ name: 'vinix-os.org', visits: 3 }]
	html := tracker.stats_html('/traffic?day=${day}', PageConfig{})
	assert html.contains('<a href="https://vinix-os.org" title="vinix-os.org" rel="nofollow noreferrer noopener" target="_blank">vinix-os.org</a></td><td>3</td>')
	assert !html.contains('href="vinix-os.org"')
}

fn test_historical_referrer_migration_preserves_visits_and_other_sites() {
	conninfo := os.getenv('TRAFFIC_TEST_CONNINFO')
	if conninfo == '' { return }
	site := 'referrer-migration-test-${time.now().unix_micro()}'
	mut tracker := new(Config{ conninfo: conninfo, site_id: site })!
	defer {
		tracker.db.exec_param2('DELETE FROM visits WHERE site IN (\$1, \$2)', site, site + '-other') or {}
	}
	visits := [
		Visit{ site: site, visited_at: '2026-10-03T23:59:59Z', referral: 'www.vinix-os.org', referral_url: 'http://www.vinix-os.org/', country: 'US', user_agent: 'Mozilla/5.0' },
		Visit{ site: site, visited_at: '2026-10-04T00:00:00Z', referral: 'vinix-os.org', referral_url: 'http://vinix-os.org', country: 'RU', user_agent: 'Mozilla/5.0' },
		Visit{ site: site, visited_at: '2026-10-04T12:00:00Z', referral: 'www.vinix-os.org', referral_url: 'HTTPS://WWW.vinix-os.org///', country: 'GB', user_agent: 'Googlebot', is_bot: true },
		Visit{ site: site, visited_at: '2026-10-04T12:00:00Z', referral: 'www.example.com', referral_url: 'https://www.example.com/Some/Page/' },
		Visit{ site: site, visited_at: '2026-10-04T12:00:00Z', referral: 'www.example.com', referral_url: 'https://www.example.com/?q=https://www.other.com/&x=1' },
		Visit{ site: site, visited_at: '2026-10-04T12:00:00Z', referral: 'com.twitter.android', referral_url: 'android-app://com.twitter.android/' },
		Visit{ site: site, visited_at: '2026-10-04T12:00:00Z', referral: 'Direct / unknown' },
		Visit{ site: site + '-other', visited_at: '2026-10-04T12:00:00Z', referral: 'www.vinix-os.org', referral_url: 'http://www.vinix-os.org/' },
	]
	for visit in visits {
		sql tracker.db { insert visit into Visit }!
	}
	metadata_query := 'SELECT json_agg(json_build_array(id, site, visited_at, user_agent, country, is_bot) ORDER BY id)::text FROM visits WHERE site IN (\$1, \$2)'
	before := tracker.db.exec_param2(metadata_query, site, site + '-other')![0].val(0)
	migration := $embed_file('normalize_referrers.sql').to_string().replace(":'site_id'", "'${site}'")
	tracker.db.exec(migration)!
	assert tracker.db.exec_param2(metadata_query, site, site + '-other')![0].val(0) == before
	for visit in visits[..visits.len - 1] {
		rows := tracker.db.exec_param2('SELECT referral, referral_url FROM visits WHERE site = \$1 AND referral_url = \$2', site, normalize_referrer_url(visit.referral_url))!
		assert rows.len > 0
		for row in rows {
			assert row.val(0) == visit.referral.trim_string_left('www.')
			assert row.val(1) == normalize_referrer_url(visit.referral_url)
		}
	}
	other := tracker.db.exec_param('SELECT referral, referral_url FROM visits WHERE site = \$1', site + '-other')!
	assert other[0].val(0) == 'www.vinix-os.org'
	assert other[0].val(1) == 'http://www.vinix-os.org/'
	before_repeat := tracker.stats_data('2026-10-04')!
	tracker.db.exec(migration)!
	assert tracker.stats_data('2026-10-04')! == before_repeat
	assert tracker.db.exec_param2(metadata_query, site, site + '-other')![0].val(0) == before
}

fn test_bot_detection_and_country_normalization() {
	assert is_bot_request('Mozilla/5.0 (compatible; Googlebot/2.1)', '/')
	assert is_bot_request('Mozilla/5.0', '/wp-admin/')
	assert !is_bot_request('Mozilla/5.0', '/')
	assert country_code(' RU ') == 'RU'
	assert country_code('T1') == 'Unknown'
}

fn test_stats_groups_hosts_and_separates_full_urls() {
	visits := [
		Visit{ visited_at: '2026-09-09T18:06:13.123Z', referral: 'news.ycombinator.com', referral_url: 'https://news.ycombinator.com/item?id=1' },
		Visit{ visited_at: '2026-09-09T18:07:13.123Z', referral: 'news.ycombinator.com', referral_url: 'https://news.ycombinator.com/item?id=2' },
	]
	html := render_stats(visits, '2026-09-09', PageConfig{})
	assert html.contains('<td>news.ycombinator.com</td><td>2</td>')
	assert html.contains('item?id=1')
	assert html.contains('item?id=2')
	assert html.contains('rel="nofollow noreferrer noopener"')
}

fn test_referral_tables_show_only_humans_on_the_selected_day() {
	visits := [
		Visit{ visited_at: '2026-10-03T23:59:59.999999Z', referral: 'shared.example', referral_url: 'https://shared.example/' },
		Visit{ visited_at: '2026-10-04T00:00:00Z', referral: 'shared.example', referral_url: 'https://shared.example/' },
		Visit{ visited_at: '2026-10-04T23:59:59.999999Z', referral: 'shared.example', referral_url: 'https://shared.example/' },
		Visit{ visited_at: '2026-10-05T00:00:00Z', referral: 'shared.example', referral_url: 'https://shared.example/' },
		Visit{ visited_at: '2026-10-03T12:00:00Z', referral: 'previous.example', referral_url: 'https://previous.example/' },
		Visit{ visited_at: '2026-10-05T12:00:00Z', referral: 'next.example', referral_url: 'https://next.example/' },
		Visit{ visited_at: '2026-10-04T12:00:00Z', referral: 'bot.example', referral_url: 'https://bot.example/', is_bot: true },
		Visit{ visited_at: '2026-10-04T12:00:00Z', referral: 'Direct / unknown' },
	]
	html := render_stats(visits, '2026-10-04', PageConfig{})
	assert html.contains('Top human referrals</p><span>2026-10-04 · UTC</span>')
	assert html.contains('Top human referrer URLs</p><span>Top 30 · 2026-10-04 · UTC</span>')
	assert html.contains('<td>shared.example</td><td>2</td>')
	assert html.contains('>https://shared.example/</a></td><td>2</td>')
	assert html.contains('<td>Direct / unknown</td><td>1</td>')
	assert !html.contains('previous.example')
	assert !html.contains('next.example')
	assert !html.contains('bot.example')

	empty_html := render_stats(visits, '2026-10-06', PageConfig{})
	assert empty_html.contains('No human visits have been recorded for this day.')
	assert empty_html.contains('No human referrer URLs have been recorded for this day.')
	assert !empty_html.contains('shared.example')
}

fn test_database_referrals_are_filtered_by_day_site_and_bot_status() {
	conninfo := os.getenv('TRAFFIC_TEST_CONNINFO')
	if conninfo == '' {
		return
	}
	site := 'referrals-test-${time.now().unix_micro()}'
	mut tracker := new(Config{ conninfo: conninfo, site_id: site })!
	defer {
		tracker.db.exec_param2('DELETE FROM visits WHERE site IN (\$1, \$2)', site, site + '-other') or {}
	}
	visits := [
		Visit{ site: site, visited_at: '2026-10-03T23:59:59.999999Z', referral: 'shared.example', referral_url: 'https://shared.example/' },
		Visit{ site: site, visited_at: '2026-10-04T00:00:00Z', referral: 'shared.example', referral_url: 'https://shared.example/' },
		Visit{ site: site, visited_at: '2026-10-04T23:59:59.999999Z', referral: 'shared.example', referral_url: 'https://shared.example/' },
		Visit{ site: site, visited_at: '2026-10-05T00:00:00Z', referral: 'shared.example', referral_url: 'https://shared.example/' },
		Visit{ site: site, visited_at: '2026-10-03T12:00:00Z', referral: 'previous.example', referral_url: 'https://previous.example/' },
		Visit{ site: site, visited_at: '2026-10-05T12:00:00Z', referral: 'next.example', referral_url: 'https://next.example/' },
		Visit{ site: site, visited_at: '2026-10-04T12:00:00Z', referral: 'bot.example', referral_url: 'https://bot.example/', is_bot: true },
		Visit{ site: site, visited_at: '2026-10-04T12:00:00Z', referral: 'Direct / unknown' },
		Visit{ site: site + '-other', visited_at: '2026-10-04T12:00:00Z', referral: 'other.example', referral_url: 'https://other.example/' },
	]
	for visit in visits {
		sql tracker.db {
			insert visit into Visit
		}!
	}
	stats := tracker.stats_data('2026-10-04')!
	assert stats.total_human == 7
	assert stats.selected_human == 3
	assert stats.selected_bots == 1
	assert stats.referrals == [ReferralCount{ name: 'shared.example', visits: 2 }, ReferralCount{ name: 'Direct / unknown', visits: 1 }]
	assert stats.referral_urls == [ReferralCount{ name: 'https://shared.example/', visits: 2 }]
	previous := tracker.stats_data('2026-10-03')!
	assert previous.referrals == [ReferralCount{ name: 'previous.example', visits: 1 }, ReferralCount{ name: 'shared.example', visits: 1 }]
	assert previous.referral_urls == [ReferralCount{ name: 'https://previous.example/', visits: 1 }, ReferralCount{ name: 'https://shared.example/', visits: 1 }]
	empty := tracker.stats_data('2026-10-06')!
	assert empty.referrals.len == 0
	assert empty.referral_urls.len == 0
	html := tracker.stats_html('/traffic?day=2026-10-04', PageConfig{})
	assert html.contains('Top human referrals</p><span>2026-10-04 · UTC</span>')
	assert html.contains('Top human referrer URLs</p><span>Top 30 · 2026-10-04 · UTC</span>')
	assert html.contains('<td>shared.example</td><td>2</td>')
	assert !html.contains('previous.example')
	assert !html.contains('next.example')
	assert !html.contains('bot.example')
	assert !html.contains('other.example')
}

fn test_stats_escapes_and_shortens_referrer_urls() {
	long_url := 'https://example.com/?q=' + 'a'.repeat(200) + '&x="/><script>'
	html := render_stats([Visit{ visited_at: '2026-09-09T18:06:13.123Z', referral: 'example.com', referral_url: long_url }], '2026-09-09', PageConfig{})
	assert !html.contains('<script>')
	assert html.contains('&lt;script&gt;')
	assert html.contains('…')
}

fn test_stats_page_uses_its_configured_site_and_route() {
	html := render_stats([]Visit{}, '2026-09-09', PageConfig{ site_name: 'Example', stats_path: '/private/traffic' })
	assert html.contains('<h1>Example traffic</h1>')
	assert html.contains('action="/private/traffic"')
}

fn test_stats_marks_and_lists_noted_days() {
	today := day_key(time.now())
	stats := StatsData{
		daily_human:  { today: 7 }
		hourly_human: []int{len: 24}
		day_notes:    { today: 'Front page of <HN>' }
	}
	html := render_aggregated_stats(stats, today, PageConfig{ stats_path: '/private/traffic' }, false, stats_days_to_show)
	assert html.contains('<li class="traffic-chart-day is-selected has-note">')
	assert html.contains('title="${today}: 7 visits — Front page of &lt;HN&gt;"')
	assert html.contains('<span class="traffic-chart-tooltip-note">Front page of &lt;HN&gt;</span>')
	assert html.contains('<ul class="traffic-notes" aria-label="Notes on days"><li><a href="/private/traffic?day=${today}#traffic-hourly">${today}</a><span>Front page of &lt;HN&gt;</span></li></ul>')
	assert html.contains('<p class="traffic-day-note">Front page of &lt;HN&gt;</p>')
	assert !html.contains('<HN>')
	assert !html.contains('<form class="traffic-note-form"')
	assert !html.contains('{{')
}

fn test_stats_without_notes_has_no_note_markup() {
	today := day_key(time.now())
	html := render_aggregated_stats(StatsData{ hourly_human: []int{len: 24} }, today, PageConfig{}, false, stats_days_to_show)
	// The page embeds its stylesheet, so look for markup rather than class names.
	assert !html.contains('has-note"')
	assert !html.contains('<ul class="traffic-notes"')
	assert !html.contains('<p class="traffic-day-note"')
	assert !html.contains('{{')
	assert !render_stats([]Visit{}, today, PageConfig{}).contains('{{')
}

fn test_note_form_is_offered_only_when_notes_are_editable() {
	stats := StatsData{
		hourly_human: []int{len: 24}
		day_notes:    { '2026-09-17': 'Release "0.5"' }
	}
	html := render_aggregated_stats(stats, '2026-09-17', PageConfig{ stats_path: '/private/traffic' }, true, stats_days_to_show)
	assert html.contains('<form class="traffic-note-form" action="/private/traffic" method="post"><input type="hidden" name="day" value="2026-09-17" />')
	assert html.contains('name="note" type="text" maxlength="200" value="Release &quot;0.5&quot;"')
	assert html.contains('name="key" type="password"')
	assert !html.contains('<p class="traffic-day-note"')
}

fn test_day_notes_are_kept_to_one_bounded_line() {
	assert clean_day_note('  Front page\r\n of\tHN  ') == 'Front page of HN'
	assert clean_day_note(' \n ') == ''
	assert clean_day_note('é'.repeat(300)).runes().len == day_note_max_len
}

// Needs a scratch PostgreSQL database, so it only runs when one is named:
// TRAFFIC_TEST_CONNINFO='host=/tmp dbname=traffic_test' v test .
fn test_day_notes_are_saved_per_site_behind_the_key() {
	conninfo := os.getenv('TRAFFIC_TEST_CONNINFO')
	if conninfo == '' {
		return
	}
	site := 'notes-test-${time.now().unix_micro()}'
	mut tracker := new(Config{ conninfo: conninfo, site_id: site, notes_key: 'secret' })!
	defer {
		tracker.db.exec_param('DELETE FROM traffic_day_notes WHERE site LIKE \$1', site + '%') or {}
	}
	mut read_only := new(Config{ conninfo: conninfo, site_id: site })!
	mut other_site := new(Config{ conninfo: conninfo, site_id: site + '-other', notes_key: 'secret' })!
	old_day := '2020-02-29'

	if _ := tracker.save_day_note(old_day, 'nope', 'wrong') { assert false }
	if _ := tracker.save_day_note(old_day, 'nope', '') { assert false }
	if _ := read_only.save_day_note(old_day, 'nope', '') { assert false }
	if _ := tracker.save_day_note('2020-02-30', 'nope', 'secret') { assert false }
	if _ := tracker.save_day_note("2020-02-29'; --", 'nope', 'secret') { assert false }
	assert tracker.stats_data(old_day)!.day_notes.len == 0

	tracker.save_day_note(old_day, ' Launch\nday ', 'secret')!
	tracker.save_day_note(old_day, 'Front page of HN', 'secret')!
	today := day_key(time.now())
	tracker.save_day_note(today, 'Today', 'secret')!
	// The charted days come back with every request, older days only when selected.
	assert tracker.stats_data(old_day)!.day_notes == { old_day: 'Front page of HN', today: 'Today' }
	assert tracker.stats_data(today)!.day_notes == { today: 'Today' }
	assert other_site.stats_data(old_day)!.day_notes.len == 0
	assert read_only.stats_html('/t?day=${old_day}', PageConfig{}).contains('<p class="traffic-day-note">Front page of HN</p>')
	assert tracker.stats_html('/t?day=${old_day}', PageConfig{}).contains('value="Front page of HN"')

	tracker.save_day_note(old_day, '  ', 'secret')!
	assert tracker.stats_data(old_day)!.day_notes == { today: 'Today' }
}
