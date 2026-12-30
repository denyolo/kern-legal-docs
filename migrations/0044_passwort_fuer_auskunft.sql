-- 0044: Auskunft und Export auf Anfrage (Art. 15 und 20 DSGVO): Das Passwort für die Datei wartet im Konto
--       der Person. Dazu deckt die Audit-Funktion admin_inspect_user_data jetzt alle Tabellen des Backups ab.
--
-- Warum: Wer seine Daten haben möchte, schreibt eine E-Mail und nennt seine Kennung. Die Datei geht per
-- E-Mail zurück, verschlüsselt. Das Passwort steht nie in einer E-Mail: KERN zeigt es in den Einstellungen,
-- und nur in dem Konto, dessen Daten in der Datei stehen. So kann die Datei nur öffnen, wer in diesem Konto
-- angemeldet ist. Einen Ausweis oder eine Telefonnummer braucht es dafür nicht.
--
-- Was diese Migration tut:
--   1. Tabelle export_passwords: Kennung, Passwort, angelegt am, gültig bis (höchstens 31 Tage, Standard
--      30 Tage). Höchstens ein Passwort pro Konto. Die Prüfung lässt nur ein Zufalls-Passwort zu (fünf
--      Gruppen aus vier Zeichen), also nie einen Text oder einen Link.
--      RLS an, eine Regel: Ein angemeldetes Konto liest seine eigene Zeile, solange sie gültig ist.
--      Schreiben kann kein Konto und keine Server-Funktion (keine Rechte für anon und service_role, für
--      authenticated nur SELECT), nur der Betreiber mit dem Werkzeug für Auskünfte.
--   2. Job export-passwoerter-aufraeumen: löscht abgelaufene Zeilen täglich um 03:47 UTC. Lesen lässt sich
--      eine abgelaufene Zeile schon vorher nicht mehr (Regel in 1).
--   3. admin_inspect_user_data: gleicher Aufruf, gleiche Rechte. Neu sind affirmation_practice_events,
--      article_reads, conversation_history, meditation_ratings und summaries. Damit liefert sie alle
--      Tabellen, in denen Einträge aus der App liegen, und der Eintrag im admin_access_log nennt sie alle.
--      Eine Auskunft liest die Einträge eines Kontos nur über diese Funktion.
--
-- Bewusst nicht in den Tabellen-Listen der App und der Lösch-Funktionen:
--   - Beim Löschen des Kontos verschwindet die Zeile von selbst (ON DELETE CASCADE).
--   - „Nur auf diesem Gerät“ löscht die Einträge des Backups über die Rechte der App. Hier hat die App kein
--     Löschrecht, das Leeren bräche an dieser Tabelle ab. Ein Passwort ist auch kein Eintrag aus der App.
--   - Beim Wechsel in ein anderes Konto zieht die Zeile nicht mit um: Die Datei gehört zum alten Konto.
--
-- Prüfen:    select relacl from pg_class where oid = 'public.export_passwords'::regclass;
--            select policyname, cmd, roles, qual from pg_policies where tablename = 'export_passwords';
--            select jobname, schedule, command, active from cron.job;
-- Läufe:     select status, start_time, return_message from cron.job_run_details
--            where jobid = (select jobid from cron.job where jobname = 'export-passwoerter-aufraeumen')
--            order by start_time desc limit 5;
-- Wartend:   select count(*) from public.export_passwords;
--
-- Deploy (NICHT db push): supabase db query --linked --file <diese Datei>
-- Vorher in einer abgebrochenen Transaktion geprüft (Probe mit RAISE EXCEPTION).

BEGIN;

-- 1) Das Passwort wartet beim Konto
CREATE TABLE IF NOT EXISTS public.export_passwords (
  user_id    UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  -- 32 Zeichen ohne I, O, 0 und 1, zwanzig davon: 100 Bit Zufall
  password   TEXT NOT NULL CHECK (password ~ '^[A-HJ-NP-Z2-9]{4}(-[A-HJ-NP-Z2-9]{4}){4}$'),
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  expires_at TIMESTAMPTZ NOT NULL DEFAULT now() + interval '30 days',
  CONSTRAINT chk_export_passwords_frist
    CHECK (expires_at > created_at AND expires_at <= created_at + interval '31 days')
);

ALTER TABLE public.export_passwords ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.export_passwords FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON TABLE public.export_passwords TO authenticated;

DROP POLICY IF EXISTS export_passwords_select ON public.export_passwords;
CREATE POLICY export_passwords_select ON public.export_passwords
  FOR SELECT TO authenticated
  USING (auth.uid() = user_id AND expires_at > now());

COMMENT ON TABLE public.export_passwords IS
  'Passwort für die Datei einer Auskunft oder eines Exports (Art. 15 und 20 DSGVO, Migration 0044). '
  'Höchstens eines pro Konto, 30 Tage gültig. Lesen kann es nur das Konto selbst (RLS), schreiben nur der '
  'Betreiber mit dem Werkzeug für Auskünfte. Abgelaufene löscht der Job export-passwoerter-aufraeumen.';

-- 2) Abgelaufene täglich löschen, zehn Minuten nach telemetry-geloeschte-konten
SELECT cron.schedule(
  'export-passwoerter-aufraeumen',
  '47 3 * * *',
  $$DELETE FROM public.export_passwords WHERE expires_at <= now()$$
);

-- 3) Audit-Funktion: alle Tabellen des Backups, und eine leere JWT-Einstellung stört nicht mehr. Sonst wie
--    0003 (Rolle, Begründung, Eintrag vor dem Lesen).
CREATE OR REPLACE FUNCTION public.admin_inspect_user_data(
  target_user_id UUID,
  reason TEXT
)
RETURNS TABLE (
  source_table TEXT,
  row_data     JSONB
)
LANGUAGE plpgsql
AS $$
DECLARE
  caller_id UUID;
BEGIN
  -- Verteidigungslinie 1: Caller muss Admin-Rolle sein.
  -- Dashboard läuft als postgres/supabase_admin; API als service_role.
  IF current_user NOT IN ('postgres', 'supabase_admin', 'service_role') THEN
    RAISE EXCEPTION 'admin_inspect_user_data is restricted to admin callers (got role: %)', current_user;
  END IF;

  -- Caller-ID für Audit-Eintrag:
  -- • API-Call: aus JWT-Claim 'sub'
  -- • Dashboard-Call: kein JWT vorhanden → leere UUID als Marker
  -- 0044: Eine leere Einstellung zählt wie keine. Auf einer wiederverwendeten Verbindung kann sie leer statt
  -- gar nicht gesetzt sein, dann brach die Funktion hier ab (22P02).
  caller_id := COALESCE(
    (NULLIF(current_setting('request.jwt.claims', true), '')::jsonb->>'sub')::uuid,
    '00000000-0000-0000-0000-000000000000'::uuid
  );

  -- Verteidigungslinie 2: Reason-Länge validieren (gegen lazy "test"-Reasons).
  IF length(trim(reason)) < 10 THEN
    RAISE EXCEPTION 'Reason must be at least 10 characters — document why you''re accessing this user''s data';
  END IF;

  -- Audit-Eintrag (passiert IMMER vor dem Daten-Return).
  INSERT INTO public.admin_access_log (
    admin_user_id, accessed_user_id, accessed_tables, reason
  )
  VALUES (
    caller_id,
    target_user_id,
    ARRAY['profiles', 'reflections', 'insights', 'sessions', 'affirmations', 'goals', 'life_areas', 'blockade_meta',
          'affirmation_practice_events', 'article_reads', 'conversation_history', 'meditation_ratings', 'summaries'],
    reason
  );

  -- Daten-Return: aggregiert aus allen Tabellen, in denen Einträge aus der App liegen.
  RETURN QUERY
    SELECT 'profile'::TEXT,        to_jsonb(p) FROM public.profiles p        WHERE p.user_id = target_user_id
    UNION ALL
    SELECT 'goal'::TEXT,           to_jsonb(g) FROM public.goals g           WHERE g.user_id = target_user_id
    UNION ALL
    SELECT 'life_area'::TEXT,      to_jsonb(la) FROM public.life_areas la    WHERE la.user_id = target_user_id
    UNION ALL
    SELECT 'reflection'::TEXT,     to_jsonb(r) FROM public.reflections r     WHERE r.user_id = target_user_id
    UNION ALL
    SELECT 'insight'::TEXT,        to_jsonb(i) FROM public.insights i        WHERE i.user_id = target_user_id
    UNION ALL
    SELECT 'session'::TEXT,        to_jsonb(s) FROM public.sessions s        WHERE s.user_id = target_user_id
    UNION ALL
    SELECT 'affirmation'::TEXT,    to_jsonb(a) FROM public.affirmations a    WHERE a.user_id = target_user_id
    UNION ALL
    SELECT 'blockade_meta'::TEXT,  to_jsonb(bm) FROM public.blockade_meta bm WHERE bm.user_id = target_user_id
    UNION ALL
    SELECT 'affirmation_practice_event'::TEXT, to_jsonb(ape) FROM public.affirmation_practice_events ape
      WHERE ape.user_id = target_user_id
    UNION ALL
    SELECT 'article_read'::TEXT,   to_jsonb(ar) FROM public.article_reads ar WHERE ar.user_id = target_user_id
    UNION ALL
    SELECT 'conversation_history'::TEXT, to_jsonb(ch) FROM public.conversation_history ch
      WHERE ch.user_id = target_user_id
    UNION ALL
    SELECT 'meditation_rating'::TEXT, to_jsonb(mr) FROM public.meditation_ratings mr WHERE mr.user_id = target_user_id
    UNION ALL
    SELECT 'summary'::TEXT,        to_jsonb(sm) FROM public.summaries sm     WHERE sm.user_id = target_user_id;
END;
$$;

REVOKE EXECUTE ON FUNCTION public.admin_inspect_user_data(UUID, TEXT) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.admin_inspect_user_data(UUID, TEXT) FROM authenticated;
REVOKE EXECUTE ON FUNCTION public.admin_inspect_user_data(UUID, TEXT) FROM anon;
GRANT  EXECUTE ON FUNCTION public.admin_inspect_user_data(UUID, TEXT) TO service_role;
GRANT  EXECUTE ON FUNCTION public.admin_inspect_user_data(UUID, TEXT) TO postgres;

COMMIT;

NOTIFY pgrst, 'reload schema';
