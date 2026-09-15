module traffic

fn test_referral_host_keeps_only_the_hostname() {
	assert referral_host('https://News.YCombinator.com/item?id=1') == 'news.ycombinator.com'
	assert referral_host('not a URL') == 'Direct / unknown'
	assert referral_host('') == 'Direct / unknown'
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
