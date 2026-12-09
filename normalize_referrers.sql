-- Normalize historical referrers for one site after deploying the updated
-- tracker. Back up the database before running:
-- psql "$SITE_DB_CONNINFO" -v ON_ERROR_STOP=1 -v site_id=vinix -f normalize_referrers.sql
-- Keep these expressions in sync with traffic.v's referrer normalization.
BEGIN;

WITH normalized AS (
	SELECT id,
		rtrim(regexp_replace(btrim(referral, E' \t\n\r\f' || chr(11)), '^www\.', '', 'i'), '/') AS referral,
		rtrim(regexp_replace(regexp_replace(btrim(referral_url, E' \t\n\r\f' || chr(11)), '^(https?://|//)', '', 'i'), '^www\.', '', 'i'), '/') AS referral_url
	FROM visits
	WHERE site = :'site_id'
), updated AS (
	UPDATE visits AS v
	SET referral = n.referral, referral_url = n.referral_url
	FROM normalized AS n
	WHERE v.id = n.id
		AND (v.referral IS DISTINCT FROM n.referral OR v.referral_url IS DISTINCT FROM n.referral_url)
	RETURNING v.id
)
SELECT COUNT(*) AS normalized_visits FROM updated;

COMMIT;
