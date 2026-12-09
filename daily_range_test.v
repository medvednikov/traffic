module traffic

import os
import time

fn test_daily_range_defaults_to_30_and_accepts_only_7_or_30() {
	assert requested_stats_days('/traffic?days=7') == 7
	assert requested_stats_days('/traffic?day=2026-10-04&days=7') == 7
	assert requested_stats_days('/traffic?days=%37') == 7
	for url in ['/traffic', '/traffic?days=30', '/traffic?days=', '/traffic?days=0',
		'/traffic?days=-7', '/traffic?days=365', '/traffic?days=7oops', '/traffic?day=7'] {
		assert requested_stats_days(url) == 30
	}
}

fn test_daily_range_filters_days_and_notes_and_rescales_bars() {
	now := time.now()
	today := day_key(now)
	first_week_day := day_key(now.add_days(-6))
	before_week := day_key(now.add_days(-7))
	first_month_day := day_key(now.add_days(-29))
	before_month := day_key(now.add_days(-30))
	stats := StatsData{
		total_human:   635
		last_30_human: 135
		daily_human:   {
			today:           5
			first_week_day:  10
			before_week:     100
			first_month_day: 20
			before_month:    500
		}
		hourly_human:  []int{len: 24}
		day_notes:     {
			first_week_day:  'Week boundary'
			before_week:     'Outside week'
			first_month_day: 'Month boundary'
			before_month:    'Outside month'
		}
	}
	config := PageConfig{
		stats_path: '/private/traffic'
	}
	week := render_aggregated_stats(stats, today, config, true, 7)
	week_chart :=
		week.all_after('aria-label="Human visits per day, last 7 days">').all_before('</ol>')
	assert week_chart.count('<li ') == 7
	assert week_chart.contains('title="${first_week_day}: 10 visits')
	assert week_chart.contains('style="height: 100%"')
	assert week_chart.contains('title="${today}: 5 visits')
	assert week_chart.contains('style="height: 50%"')
	assert !week_chart.contains(before_week)
	assert week.contains('Week boundary')
	assert !week.contains('Outside week')
	assert !week.contains('Month boundary')
	assert !week.contains('Outside month')
	assert week.contains('style="--traffic-days: 7"')
	assert week.contains('href="/private/traffic?day=${today}&amp;days=7#traffic-daily" aria-current="true">Last 7 days</a>')
	assert week.contains('href="/private/traffic?day=${today}&amp;days=30#traffic-daily">Last 30 days</a>')
	assert week_chart.contains('href="/private/traffic?day=${today}&amp;days=7#traffic-hourly"')
	assert week.contains('<a href="/private/traffic?day=${first_week_day}&amp;days=7#traffic-hourly">${first_week_day}</a>')
	assert week.count('name="days" value="7"') == 2
	assert week.contains('<span>Humans, last 30 days</span><strong>135</strong>')
	assert week.all_after('aria-label="Human visits by hour for ${today}, UTC">').all_before('</ol>').count('<li ') == 24
	assert !week.contains('{{')

	month := render_aggregated_stats(stats, today, config, false, 30)
	month_chart :=
		month.all_after('aria-label="Human visits per day, last 30 days">').all_before('</ol>')
	assert month_chart.count('<li ') == 30
	assert month_chart.contains('title="${first_month_day}: 20 visits')
	assert month_chart.contains('title="${before_week}: 100 visits')
	assert month_chart.contains('style="height: 100%"')
	assert month_chart.contains('style="height: 5%"')
	assert !month_chart.contains(before_month)
	assert month.contains('Month boundary')
	assert !month.contains('Outside month')
	assert month.contains('style="--traffic-days: 30"')
	assert month.contains('href="/private/traffic?day=${today}&amp;days=30#traffic-daily" aria-current="true">Last 30 days</a>')
	assert !month.contains('{{')
}

fn test_stats_url_selects_daily_chart_range() {
	conninfo := os.getenv('TRAFFIC_TEST_CONNINFO')
	if conninfo == '' { return }
	mut tracker := new(Config{
		conninfo: conninfo
		site_id:  'daily-range-test-${time.now().unix_micro()}'
	})!
	for query, days in {
		'':              30
		'?days=7':       7
		'?days=30':      30
		'?days=invalid': 30
	} {
		html := tracker.stats_html('/traffic${query}', PageConfig{})
		chart :=
			html.all_after('aria-label="Human visits per day, last ${days} days">').all_before('</ol>')
		assert chart.count('<li ') == days
		assert !html.contains('{{')
	}
}
