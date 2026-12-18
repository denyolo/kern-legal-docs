-- 0043: Nutzungszahlen gelöschter Konten bekommen einen neuen, zufälligen Decknamen, und die Sperre
--       gegen die Nutzungszahlen geht beim Wechsel in ein bestehendes Konto mit.
--
-- Warum: Die Nutzungszahlen (usage_events) stehen unter einem Decknamen, nie unter der Kennung
-- (telemetry_hash_user_id: SHA-256 aus Kennung und geheimem Salz). Nach dem Löschen eines Kontos
-- blieben sie unter diesem Decknamen stehen. Weil die Kennung noch eine Weile anderswo steht (etwa in
-- Protokollen oder einer E-Mail), ließen sie sich ihr darüber weiter zuordnen. Entscheidung des
-- Inhabers am 15.12.2026: Sie bekommen einen neuen, zufälligen Decknamen mit dem festen Kennzeichen
-- „geloescht-“, ebenso ihre Sitzungs-Kennungen, je Konto und je alte Sitzung genau ein neuer Wert.
-- Innerhalb eines gelöschten Kontos bleibt das Zählen nach Menschen so gleich. Teilte das gelöschte
-- Konto eine App-Sitzung mit einem bestehenden (bei manchen Kontowechseln und in App-Versionen vor
-- 1.2.7 auch nach „Konto löschen“), trennt der Job diese Verbindung bewusst: Dort zählen danach zwei
-- Menschen. Am Kennzeichen lassen sich diese Zeilen später sicher erkennen und, falls gewünscht, mit
-- einem Befehl ganz löschen.
--
-- Wie (Entscheidung 18.12.2026): ein nächtlicher Job (pg_cron, wie die Sperrliste in 0042) statt
-- Aufrufen in jedem Weg, auf dem ein Konto gelöscht wird. Er sucht Decknamen, zu denen es kein Konto
-- mehr gibt, und erfasst so jeden Weg: „Konto löschen“ in der App, das Aufräumen nach einem
-- Kontowechsel, Löschanfragen per E-Mail, das Dashboard und künftige Werkzeuge. Dafür rechnet er die
-- Decknamen aller Konten aus und vergleicht sie mit den Zahlen, ohne etwas auszugeben. Neue Zahlen
-- kommen unter einem gelöschten Konto nicht mehr an (0042: log_usage_event speichert für eine Kennung
-- ohne Konto nichts), das Ergebnis eines Laufs bleibt also. Spätestens am Tag nach dem Löschen ist
-- der neue Deckname da.
--
-- Was diese Migration tut:
--   1. telemetry_geloeschte_konten(p_hoechstens): gibt jedem Decknamen ohne Konto einen neuen.
--      Bricht ab und ändert nichts, wenn das Salz fehlt, wenn keine Konten lesbar sind oder wenn es
--      mehr als p_hoechstens Decknamen auf einmal wären (Standard 100, weit über dem, was an einem Tag
--      gelöscht wird). Das fängt Fehler, die sonst alle Zahlen umschlüsseln würden, etwa ein
--      geändertes Salz. Rückgabe: Zahl der umgeschlüsselten Decknamen.
--   2. Job telemetry-geloeschte-konten: täglich 03:37 UTC, zehn Minuten nach der Sperrliste.
--   3. telemetry_sperre_mitnehmen(p_alt, p_neu) für delete-orphan (Entscheidung 17.12.2026): Steht der
--      Deckname des alten Kontos auf der Sperrliste, wandert der Eintrag samt Datum zum Decknamen des
--      bleibenden Kontos. Jeder Wechsel in ein bestehendes Konto endet in delete-orphan, dort sind
--      beide Kennungen bekannt. Nur für service_role.
--   4. Prüfung auf user_id_hashed: nur ein echter Deckname (64 Zeichen 0-9 und a-f), ein neuer
--      („geloescht-“ und 32 Zeichen 0-9 und a-f) oder leer. So bleibt das Kennzeichen eindeutig.
--
-- Ergänzung zu 0042: Dort steht, ein Deckname komme nur bei einem Widerspruch und nur durch den
-- Betreiber mit einem eigenen Werkzeug auf die Sperrliste. Seit 0043 verschiebt außerdem delete-orphan
-- beim Wechsel in ein bestehendes Konto den Eintrag des alten Kontos auf das bleibende, ohne Werkzeug.
-- Die bisherigen Zahlen des bleibenden Kontos bleiben dabei stehen. Die Kennung des bleibenden Kontos
-- schickt die App mit, sie ist nicht durch ein Token belegt. Deshalb verschiebt die Funktion den
-- Eintrag, statt ihn zu kopieren: So wirkt ein Widerspruch für höchstens ein bleibendes Konto, auch
-- bei gleichzeitigen Aufrufen.
--
-- 🚨 Testkonten: Ihre Nutzungszahlen vor dem nächsten nächtlichen Lauf löschen, über den Decknamen
-- ihrer bekannten Kennung (telemetry_hash_user_id rechnet auch ohne Konto), bei einer Löschung per
-- Befehl im selben Befehl. Das gilt auch, wenn ein Testkonto im Test über die App gelöscht wird oder
-- beim Kontowechsel von selbst verschwindet. Sonst bekommen seine Zahlen einen neuen Decknamen, und
-- die Statistik erkennt sie nicht mehr als Test (sie filtert über den Anfang des alten Decknamens):
-- Sie zählten dauerhaft als echte Menschen.
-- 🚨 Werkzeuge, die viele Konten auf einmal löschen, rufen danach telemetry_geloeschte_konten mit
-- passender Grenze selbst auf. Sonst bricht der nächtliche Lauf an der Grenze ab, und nichts wird
-- umgeschlüsselt, bis jemand eingreift.
-- Wie 0042: Ändert sich je das Salz oder der Rechenweg von telemetry_hash_user_id, sähe jeder
-- Deckname verwaist aus. Die Grenze hier fängt das für die Nutzungszahlen ab, die Sperrliste in 0042
-- hat keine. Eine solche Änderung muss die Decknamen in usage_events und telemetry_optout in derselben
-- Transaktion umrechnen.
-- Der Job gehört zu dem, was wir Nutzern zusagen: nie abschalten oder entfernen, ohne die Zusagen zu
-- ändern. Seinen Lauf regelmäßig ansehen (Abfrage „Läufe“ unten), ein Abbruch fällt sonst niemandem auf.
--
-- Prüfen:    select jobname, schedule, command, username, active from cron.job;
-- Läufe:     select status, start_time, return_message from cron.job_run_details
--            where jobid = (select jobid from cron.job where jobname = 'telemetry-geloeschte-konten')
--            order by start_time desc limit 5;
-- Bestand:   select count(*) filter (where user_id_hashed like 'geloescht-%') as neu,
--                   count(*) filter (where user_id_hashed ~ '^[0-9a-f]{64}$') as echt
--            from public.usage_events;
-- Von Hand:  select public.telemetry_geloeschte_konten();        -- Grenze 100
--            select public.telemetry_geloeschte_konten(500);     -- nur nach Blick auf die Zahl
--
-- Deploy (NICHT db push): supabase db query --linked --file <diese Datei>
-- Reihenfolge: erst diese Migration, dann delete-orphan deployen (ruft telemetry_sperre_mitnehmen).
-- Vorher in einer abgebrochenen Transaktion geprüft (Probe mit RAISE EXCEPTION).

BEGIN;

-- 1) Decknamen ohne Konto bekommen einen neuen
CREATE OR REPLACE FUNCTION public.telemetry_geloeschte_konten(p_hoechstens INTEGER DEFAULT 100)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_alt TEXT[];
  v_decknamen INTEGER;
BEGIN
  -- Ohne Salz rechnete telemetry_hash_user_id mit einem Ersatzwert, kein Deckname passte mehr zu
  -- einem Konto, und alle Zahlen bekämen einen neuen Decknamen. Dann lieber sichtbar scheitern
  -- (cron.job_run_details).
  IF NOT EXISTS (
    SELECT 1 FROM public.app_secrets WHERE key = 'telemetry_salt' AND COALESCE(value, '') <> ''
  ) THEN
    RAISE EXCEPTION 'telemetry_geloeschte_konten: Salz fehlt, nichts geändert';
  END IF;

  -- Ohne lesbare Konten sähe ebenfalls jeder Deckname verwaist aus.
  IF NOT EXISTS (SELECT 1 FROM auth.users) THEN
    RAISE EXCEPTION 'telemetry_geloeschte_konten: keine Konten lesbar, nichts geändert';
  END IF;

  -- Decknamen, zu denen es kein Konto mehr gibt. Nur echte (64 Zeichen 0-9 und a-f): Was schon
  -- „geloescht-“ trägt, fasst der Job nie wieder an.
  WITH konten AS MATERIALIZED (
    SELECT public.telemetry_hash_user_id(u.id) AS h FROM auth.users u
  )
  SELECT COALESCE(array_agg(DISTINCT e.user_id_hashed), '{}')
    INTO v_alt
  FROM public.usage_events e
  WHERE e.user_id_hashed ~ '^[0-9a-f]{64}$'
    AND NOT EXISTS (SELECT 1 FROM konten k WHERE k.h = e.user_id_hashed);

  v_decknamen := cardinality(v_alt);
  IF v_decknamen = 0 THEN
    RETURN 0;
  END IF;
  IF p_hoechstens IS NOT NULL AND v_decknamen > p_hoechstens THEN
    RAISE EXCEPTION 'telemetry_geloeschte_konten: % Decknamen ohne Konto, mehr als % auf einmal, nichts geändert',
      v_decknamen, p_hoechstens;
  END IF;

  -- Je alter Deckname ein neuer Wert, je Paar aus altem Decknamen und alter Sitzung ein neuer
  -- Sitzungswert. So bleibt das Zählen innerhalb eines Kontos gleich, und kein neuer Wert verbindet
  -- zwei gelöschte Konten, auch nicht, wenn sie in derselben Nacht dran sind. MATERIALIZED:
  -- gen_random_uuid läuft einmal je Zeile der Zuordnung, nicht je Zeile von usage_events. Zeilen ohne
  -- Decknamen und Zeilen bestehender Konten behalten ihre Sitzungs-Kennung: So hängt nichts mehr am
  -- Konto, das es nicht mehr gibt.
  WITH neu_h AS MATERIALIZED (
    SELECT h, 'geloescht-' || replace(gen_random_uuid()::text, '-', '') AS n
    FROM unnest(v_alt) AS h
  ),
  neu_t AS MATERIALIZED (
    SELECT s.h, s.t, 'geloescht-' || replace(gen_random_uuid()::text, '-', '') AS n
    FROM (
      SELECT DISTINCT x.user_id_hashed AS h, x.session_token AS t
      FROM public.usage_events x
      WHERE x.user_id_hashed = ANY (v_alt) AND x.session_token IS NOT NULL
    ) s
  ),
  ziel AS MATERIALIZED (
    SELECT x.id, nh.n AS neu_h, nt.n AS neu_t
    FROM public.usage_events x
    JOIN neu_h nh ON nh.h = x.user_id_hashed
    LEFT JOIN neu_t nt ON nt.h = x.user_id_hashed AND nt.t = x.session_token
  )
  UPDATE public.usage_events e
  SET user_id_hashed = z.neu_h,
      session_token  = COALESCE(z.neu_t, e.session_token)
  FROM ziel z
  WHERE e.id = z.id;

  RETURN v_decknamen;
END;
$function$;

REVOKE ALL ON FUNCTION public.telemetry_geloeschte_konten(INTEGER) FROM PUBLIC, anon, authenticated, service_role;

COMMENT ON FUNCTION public.telemetry_geloeschte_konten(INTEGER) IS
  'Migration 0043: gibt Nutzungszahlen, deren Konto es nicht mehr gibt, einen neuen, zufälligen Decknamen '
  '„geloescht-…“, ebenso ihren Sitzungs-Kennungen (je Konto und alte Sitzung ein neuer Wert). Bricht ohne '
  'Salz, ohne lesbare Konten und bei mehr als p_hoechstens Decknamen ab, ohne etwas zu ändern. Täglich per '
  'pg_cron (telemetry-geloeschte-konten). Gibt die Zahl der umgeschlüsselten Decknamen zurück.';

-- 2) Täglich 03:37 UTC, zehn Minuten nach telemetry-sperrliste-aufraeumen.
SELECT cron.schedule(
  'telemetry-geloeschte-konten',
  '37 3 * * *',
  $$SELECT public.telemetry_geloeschte_konten()$$
);

-- 3) Sperre beim Wechsel in ein bestehendes Konto mitnehmen (für delete-orphan)
CREATE OR REPLACE FUNCTION public.telemetry_sperre_mitnehmen(p_alt UUID, p_neu UUID)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_datum DATE;
BEGIN
  IF p_alt IS NULL OR p_neu IS NULL OR p_alt = p_neu THEN
    RETURN false;
  END IF;

  -- Leere Sperrliste (der Normalfall): nichts mitzunehmen. Dann hängt der Kontowechsel an nichts,
  -- auch nicht am Salz.
  IF NOT EXISTS (SELECT 1 FROM public.telemetry_optout) THEN
    RETURN false;
  END IF;

  -- Ohne Salz passte kein Deckname, und eine Sperre ginge still verloren. Dann lieber scheitern:
  -- delete-orphan löscht dann nicht, und die App versucht es später.
  IF NOT EXISTS (
    SELECT 1 FROM public.app_secrets WHERE key = 'telemetry_salt' AND COALESCE(value, '') <> ''
  ) THEN
    RAISE EXCEPTION 'telemetry_sperre_mitnehmen: Salz fehlt, nichts geändert';
  END IF;

  -- Das bleibende Konto muss es geben, sonst bleibt der Eintrag beim alten Konto.
  IF NOT EXISTS (SELECT 1 FROM auth.users u WHERE u.id = p_neu) THEN
    RETURN false;
  END IF;

  -- Verschieben statt kopieren: Die Kennung des bleibenden Kontos ist nicht durch ein Token belegt
  -- (delete-orphan bekommt sie von der App). So wirkt ein Widerspruch für höchstens ein bleibendes
  -- Konto. Bei gleichzeitigen Aufrufen löscht nur einer den Eintrag (Zeilensperre), die anderen
  -- finden danach nichts mehr. Das alte Konto braucht ihn nicht mehr: Es wird gerade aufgeräumt.
  DELETE FROM public.telemetry_optout o
  WHERE o.user_id_hashed = public.telemetry_hash_user_id(p_alt)
  RETURNING o.created_on INTO v_datum;
  IF NOT FOUND THEN
    RETURN false;
  END IF;

  INSERT INTO public.telemetry_optout (user_id_hashed, created_on)
  VALUES (public.telemetry_hash_user_id(p_neu), v_datum)
  ON CONFLICT (user_id_hashed) DO NOTHING;
  RETURN true;
END;
$function$;

REVOKE ALL ON FUNCTION public.telemetry_sperre_mitnehmen(UUID, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.telemetry_sperre_mitnehmen(UUID, UUID) TO service_role;

COMMENT ON FUNCTION public.telemetry_sperre_mitnehmen(UUID, UUID) IS
  'Migration 0043: Steht der Deckname von p_alt auf der Sperrliste telemetry_optout, wandert der Eintrag '
  'samt Datum zum Decknamen von p_neu (falls es das Konto gibt). Verschieben statt kopieren, weil p_neu '
  'nicht durch ein Token belegt ist. Für delete-orphan beim Wechsel in ein bestehendes Konto, nur '
  'service_role. Gibt true zurück, wenn ein Eintrag gewandert ist.';

COMMENT ON TABLE public.telemetry_optout IS
  'Sperrliste für Widersprüche gegen die Nutzungszahlen (Art. 21 DSGVO, Migration 0042): '
  'Decknamen wie in usage_events.user_id_hashed, für die log_usage_event nichts mehr speichert. '
  'Nur Deckname und Datum. Einträge zu gelöschten Konten entfernt der Job telemetry-sperrliste-aufraeumen. '
  'Beim Wechsel in ein bestehendes Konto verschiebt delete-orphan den Eintrag auf das bleibende Konto (0043).';

-- 4) Nur echte Decknamen, neue mit Kennzeichen oder leer (bei Ereignissen ohne Anmeldung).
--    log_usage_event schreibt nur echte (telemetry_hash_user_id: 64 Zeichen hex) oder NULL.
--    Steht zuletzt: ADD CONSTRAINT sperrt usage_events bis zum COMMIT (Prüfung von gut 57.000 Zeilen,
--    Bruchteile einer Sekunde). So warten Nutzungszahlen der Apps so kurz wie möglich. Wartet die
--    Sperre länger als 3 Sekunden (etwa hinter einer langen Abfrage), läuft die ganze Migration
--    zurück und lässt sich einfach wiederholen: Sonst stauten sich die Aufrufe der Apps dahinter und
--    brächen nach ihren eigenen Fristen ab (anon 3 s, authenticated 8 s).
SET LOCAL lock_timeout = '3s';
ALTER TABLE public.usage_events DROP CONSTRAINT IF EXISTS chk_user_id_hashed_format;
ALTER TABLE public.usage_events ADD CONSTRAINT chk_user_id_hashed_format CHECK (
  user_id_hashed IS NULL
  OR user_id_hashed ~ '^[0-9a-f]{64}$'
  OR user_id_hashed ~ '^geloescht-[0-9a-f]{32}$'
);

COMMENT ON COLUMN public.usage_events.user_id_hashed IS
  'Deckname: SHA-256 aus Kennung und Salz (telemetry_hash_user_id, 64 Zeichen hex), NULL bei Ereignissen '
  'ohne Anmeldung. Gehört er zu keinem Konto mehr, ersetzt ihn der Job telemetry-geloeschte-konten durch '
  '„geloescht-“ und 32 Zeichen hex (Migration 0043).';
COMMENT ON COLUMN public.usage_events.session_token IS
  'Sitzungs-Kennung, neu bei jeder Rückkehr in die App. In den Zeilen eines gelöschten Kontos ersetzt '
  'der Job telemetry-geloeschte-konten sie durch „geloescht-“ und 32 Zeichen hex, je Konto und alte '
  'Sitzung ein Wert (Migration 0043).';

COMMIT;

NOTIFY pgrst, 'reload schema';
