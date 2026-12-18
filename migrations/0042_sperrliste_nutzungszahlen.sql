-- 0042: Sperrliste für Widersprüche gegen die Nutzungszahlen (Art. 21 DSGVO).
--
-- Warum: Die Nutzungszahlen (usage_events) stehen unter einem Decknamen, nie unter der
-- Kennung (telemetry_hash_user_id: SHA-256 aus Kennung und geheimem Salz). Wer ihnen
-- widerspricht (Datenschutzerklärung, Abschnitt 7), dessen Zahlen sollen nicht mehr
-- gespeichert werden. Bisher kannte log_usage_event keine Ausnahme: Frühere Zahlen ließen
-- sich löschen, künftige kamen weiter. Jetzt kommt der Deckname auf eine Sperrliste, und
-- log_usage_event speichert für ihn nichts mehr. Die App braucht dafür kein Update: Sie
-- bekommt dieselbe Antwort wie sonst.
--
-- Was diese Migration tut:
--   1. Tabelle telemetry_optout: nur Deckname und Datum, keine Kennung, kein Text.
--      RLS an, keine Policy, keine Rechte für anon, authenticated und service_role.
--      Lesen und schreiben nur der Besitzer der Datenbank und die Funktionen hier.
--   2. log_usage_event: Aufruf genau wie bisher (dieselben 8 Parameter mit denselben
--      Defaults, CREATE OR REPLACE mit derselben Signatur, also keine zweite Fassung und
--      kein PGRST203). Neu sind zwei Prüfungen, beide ohne Fehler (die App bekommt dieselbe
--      Antwort wie sonst):
--      a) Gibt es das Konto zur Kennung nicht mehr, speichert sie nichts. Ein gelöschtes Konto
--         kann auf einem zweiten Gerät noch angemeldet sein, bis dessen Token abläuft (bei
--         Supabase standardmäßig eine Stunde), und von dort noch Zahlen schicken.
--      b) Steht der Deckname auf der Sperrliste, speichert sie nichts.
--      Alles andere ist die Live-Definition vom 17.12.2026 (pg_get_functiondef, gleich 0037).
--   3. telemetry_optout_cleanup(): löscht Einträge, deren Konto es nicht mehr gibt. Das ist
--      sicher, weil log_usage_event für eine Kennung ohne Konto ohnehin nichts mehr speichert
--      (2a). Rechnet die Decknamen der Konten nur aus, wenn die Sperrliste nicht leer ist, und
--      vergleicht sie nur mit ihr. Läuft täglich per pg_cron (Job telemetry-sperrliste-aufraeumen).
--      Fehlt das Salz, bricht sie ab, statt die Liste zu leeren.
--   4. service_role behält auf usage_events nur SELECT (Lesen, wie bisher) und verliert
--      TRUNCATE, REFERENCES, TRIGGER und MAINTAIN. Keines davon wurde gebraucht, und mit
--      TRUNCATE hätte sich die ganze Tabelle mit einem Befehl leeren lassen.
--
-- Eingetragen wird ein Deckname nur bei einem Widerspruch, vom Betreiber mit einem eigenen
-- Werkzeug (Probelauf, Freigabe, Protokoll). Dabei löscht er auch die bisherigen Zahlen unter
-- diesem Decknamen und die Zahlen ohne Decknamen aus denselben App-Sitzungen.
--
-- Wichtig für später: Ändert sich je das Salz oder der Rechenweg von telemetry_hash_user_id,
-- bekommt jedes Konto einen neuen Decknamen. Dann griffe die Sperrliste nicht mehr, und der
-- tägliche Job löschte beim nächsten Lauf die ganze Liste. Eine solche Änderung muss die Liste
-- deshalb in derselben Transaktion umrechnen (je Konto alter und neuer Deckname).
-- Die beiden Prüfungen in log_usage_event und der tägliche Job gehören zu dem, was die
-- Datenschutzerklärung verspricht: nie abschalten oder entfernen, ohne sie zu ändern.
-- Wer log_usage_event später ändert, nimmt den Text aus pg_get_functiondef, nicht aus einer
-- älteren Migration, sonst fallen die Prüfungen still weg.
--
-- Prüfen:    select jobname, schedule, command, username, active from cron.job;
-- Rechte:    select relacl from pg_class where oid = 'public.telemetry_optout'::regclass;
-- Läufe:     select status, start_time, return_message from cron.job_run_details
--            where jobid = (select jobid from cron.job where jobname = 'telemetry-sperrliste-aufraeumen')
--            order by start_time desc limit 5;
-- Einträge:  select count(*) from public.telemetry_optout;
--
-- Deploy (NICHT db push): supabase db query --linked --file <diese Datei>
-- Vorher in einer abgebrochenen Transaktion geprüft (Probe mit RAISE EXCEPTION).

BEGIN;

-- 1) Sperrliste
CREATE TABLE IF NOT EXISTS public.telemetry_optout (
  user_id_hashed TEXT PRIMARY KEY CHECK (user_id_hashed ~ '^[0-9a-f]{64}$'),
  created_on     DATE NOT NULL DEFAULT CURRENT_DATE
);

ALTER TABLE public.telemetry_optout ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.telemetry_optout FROM PUBLIC, anon, authenticated, service_role;

COMMENT ON TABLE public.telemetry_optout IS
  'Sperrliste für Widersprüche gegen die Nutzungszahlen (Art. 21 DSGVO, Migration 0042): '
  'Decknamen wie in usage_events.user_id_hashed, für die log_usage_event nichts mehr speichert. '
  'Nur Deckname und Datum. Einträge zu gelöschten Konten entfernt der Job telemetry-sperrliste-aufraeumen.';

-- 2) log_usage_event: gleiche Signatur, neu nur die Prüfungen auf Konto und Sperrliste
CREATE OR REPLACE FUNCTION public.log_usage_event(
  p_event_type    TEXT,
  p_category      TEXT     DEFAULT NULL,
  p_numeric_1     INTEGER  DEFAULT NULL,
  p_numeric_2     INTEGER  DEFAULT NULL,
  p_numeric_3     INTEGER  DEFAULT NULL,
  p_session_token TEXT     DEFAULT NULL,
  p_platform      TEXT     DEFAULT NULL,
  p_app_version   TEXT     DEFAULT NULL
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_user_id UUID;
  v_user_hash TEXT;
  v_platform TEXT;
  v_app_version TEXT;
BEGIN
  -- User-ID aus JWT-Claim 'sub'. Bei anon (pre-login) NULL.
  v_user_id := NULLIF(
    current_setting('request.jwt.claims', true)::jsonb->>'sub', ''
  )::uuid;

  -- Hard-Length-Check für category + session_token, damit niemand versucht
  -- hier Inhalte reinzusmugglen.
  IF p_category IS NOT NULL AND length(p_category) > 64 THEN
    RAISE EXCEPTION 'telemetry: category must be <= 64 chars (no content)';
  END IF;
  IF p_session_token IS NOT NULL AND length(p_session_token) > 64 THEN
    RAISE EXCEPTION 'telemetry: session_token must be <= 64 chars';
  END IF;

  -- 0037: nur bekannte Plattformen, Version höchstens 32 Zeichen, sonst NULL
  -- (das Ereignis selbst wird nie deswegen abgelehnt).
  v_platform := CASE WHEN p_platform IN ('ios', 'android') THEN p_platform ELSE NULL END;
  v_app_version := CASE
    WHEN p_app_version IS NOT NULL AND length(p_app_version) <= 32 THEN p_app_version
    ELSE NULL
  END;

  -- 0042: Gibt es das Konto nicht mehr (gelöscht, auf einem anderen Gerät aber noch
  -- angemeldet, bis dessen Token abläuft), wird nichts gespeichert. Sonst kämen unter dem
  -- alten Decknamen wieder Zahlen an, auch nachdem der tägliche Job seinen Eintrag auf der
  -- Sperrliste entfernt hat. Kein Fehler: Die App bekommt dieselbe Antwort wie sonst.
  IF v_user_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM auth.users u WHERE u.id = v_user_id
  ) THEN
    RETURN;
  END IF;

  -- 0042: Widerspruch (Art. 21 DSGVO). Steht der Deckname auf der Sperrliste, wird
  -- nichts gespeichert. Kein Fehler: Die App bekommt dieselbe Antwort wie sonst.
  v_user_hash := public.telemetry_hash_user_id(v_user_id);
  IF v_user_hash IS NOT NULL AND EXISTS (
    SELECT 1 FROM public.telemetry_optout o WHERE o.user_id_hashed = v_user_hash
  ) THEN
    RETURN;
  END IF;

  INSERT INTO public.usage_events (
    event_type,
    user_id_hashed,
    category,
    numeric_1,
    numeric_2,
    numeric_3,
    session_token,
    platform,
    app_version
  ) VALUES (
    p_event_type,
    v_user_hash,
    p_category,
    p_numeric_1,
    p_numeric_2,
    p_numeric_3,
    p_session_token,
    v_platform,
    v_app_version
  );
END;
$function$;

-- Rechte wie bisher (CREATE OR REPLACE behält sie, hier zur Sicherheit noch einmal ausdrücklich).
REVOKE EXECUTE ON FUNCTION public.log_usage_event(TEXT, TEXT, INTEGER, INTEGER, INTEGER, TEXT, TEXT, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.log_usage_event(TEXT, TEXT, INTEGER, INTEGER, INTEGER, TEXT, TEXT, TEXT) TO anon, authenticated;

COMMENT ON FUNCTION public.log_usage_event(TEXT, TEXT, INTEGER, INTEGER, INTEGER, TEXT, TEXT, TEXT) IS
  'Inhaltsfreie Telemetrie (usage_events). 0037: + p_platform, p_app_version mit DEFAULT NULL, '
  'per DROP + CREATE (nie überladen, sonst PGRST203). 0042: speichert nichts für Kennungen, deren '
  'Konto es nicht mehr gibt, und nichts für Decknamen auf der Sperrliste telemetry_optout '
  '(Widerspruch, Art. 21 DSGVO).';

-- 3) Einträge zu gelöschten Konten entfernen
CREATE OR REPLACE FUNCTION public.telemetry_optout_cleanup()
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_geloescht INTEGER;
BEGIN
  -- Leere Sperrliste (der Normalfall): nichts ausrechnen.
  IF NOT EXISTS (SELECT 1 FROM public.telemetry_optout) THEN
    RETURN 0;
  END IF;

  -- Ohne Salz rechnete telemetry_hash_user_id mit einem Ersatzwert, kein Deckname passte mehr,
  -- und die ganze Liste wäre gelöscht. Dann lieber sichtbar scheitern (cron.job_run_details).
  IF NOT EXISTS (
    SELECT 1 FROM public.app_secrets WHERE key = 'telemetry_salt' AND COALESCE(value, '') <> ''
  ) THEN
    RAISE EXCEPTION 'telemetry_optout_cleanup: Salz fehlt, nichts gelöscht';
  END IF;

  WITH konten AS MATERIALIZED (
    SELECT public.telemetry_hash_user_id(u.id) AS user_id_hashed FROM auth.users u
  )
  DELETE FROM public.telemetry_optout o
  WHERE NOT EXISTS (SELECT 1 FROM konten k WHERE k.user_id_hashed = o.user_id_hashed);

  GET DIAGNOSTICS v_geloescht = ROW_COUNT;
  RETURN v_geloescht;
END;
$function$;

REVOKE ALL ON FUNCTION public.telemetry_optout_cleanup() FROM PUBLIC, anon, authenticated, service_role;

COMMENT ON FUNCTION public.telemetry_optout_cleanup() IS
  'Migration 0042: entfernt Einträge der Sperrliste telemetry_optout, deren Konto es nicht mehr gibt. '
  'Täglich per pg_cron (telemetry-sperrliste-aufraeumen). Gibt die Zahl der entfernten Einträge zurück.';

-- Täglich 03:27 UTC, zehn Minuten nach ai-reports-loeschfrist.
SELECT cron.schedule(
  'telemetry-sperrliste-aufraeumen',
  '27 3 * * *',
  $$SELECT public.telemetry_optout_cleanup()$$
);

-- 4) usage_events: service_role behält nur SELECT. Live vorher (17.12.2026):
--    service_role=rDxtm, also dazu TRUNCATE, REFERENCES, TRIGGER und MAINTAIN, keines davon gebraucht.
REVOKE TRUNCATE, REFERENCES, TRIGGER, MAINTAIN ON TABLE public.usage_events FROM service_role;

COMMIT;

NOTIFY pgrst, 'reload schema';
