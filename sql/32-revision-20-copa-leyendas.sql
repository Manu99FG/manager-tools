-- REVISIÓN 20. Ejecutar primero en un proyecto Supabase de prueba verificado.
-- No borra, recrea ni fecha partidos. No realiza la sincronización histórica
-- automáticamente: hacerlo desde administración después de desplegar la R20.
BEGIN;
ALTER TABLE public.matches ADD COLUMN IF NOT EXISTS leyendas_home_slot text;
ALTER TABLE public.matches ADD COLUMN IF NOT EXISTS leyendas_away_slot text;
ALTER TABLE public.matches ADD COLUMN IF NOT EXISTS leyendas_winner_team_code text;

CREATE OR REPLACE FUNCTION public.leyendas_r20_snapshot(p_competition_id uuid)
RETURNS jsonb LANGUAGE sql STABLE SET search_path = public, pg_temp AS $$
  SELECT jsonb_build_object(
    'competition', to_jsonb(c),
    'teams', COALESCE((SELECT jsonb_agg(to_jsonb(t) ORDER BY t.id) FROM public.competition_teams t WHERE t.competition_id = c.id), '[]'::jsonb),
    'rounds', COALESCE((SELECT jsonb_agg(to_jsonb(r) ORDER BY r.id) FROM public.competition_rounds r WHERE r.competition_id = c.id), '[]'::jsonb),
    'matches', COALESCE((SELECT jsonb_agg(to_jsonb(m) ORDER BY m.id) FROM public.matches m WHERE m.competition_id = c.id), '[]'::jsonb)
  )
  FROM public.competitions c
  WHERE c.id = p_competition_id AND lower(btrim(c.name)) = 'copa de leyendas';
$$;

CREATE OR REPLACE FUNCTION public.leyendas_r20_apply(
  p_competition_id uuid, p_snapshot jsonb, p_updates jsonb
) RETURNS boolean LANGUAGE plpgsql SET search_path = public, pg_temp AS $$
DECLARE
  item record;
  existing public.matches%ROWTYPE;
  current_snapshot jsonb;
BEGIN
  -- Serializa brevemente con escrituras de resultados/estadísticas/calendario.
  -- No se bloquea durante el cálculo realizado en el servidor de la app.
  LOCK TABLE public.competitions, public.competition_teams, public.competition_rounds,
    public.matches, public.match_player_stats IN SHARE ROW EXCLUSIVE MODE;
  current_snapshot := public.leyendas_r20_snapshot(p_competition_id);
  IF current_snapshot IS NULL THEN RAISE EXCEPTION 'No es Copa de Leyendas'; END IF;
  IF current_snapshot IS DISTINCT FROM p_snapshot THEN RETURN false; END IF;
  FOR item IN SELECT * FROM jsonb_to_recordset(p_updates) AS u(
    id uuid, home_team_code text, away_team_code text, leyendas_home_slot text, leyendas_away_slot text
  ) LOOP
    SELECT m.* INTO existing FROM public.matches m
      JOIN public.competition_rounds r ON r.id = m.round_id
      WHERE m.id = item.id AND m.competition_id = p_competition_id
        AND r.competition_id = p_competition_id
        AND r.stage IN ('ROUND_OF_16','QUARTERFINAL','SEMIFINAL','FINAL');
    IF NOT FOUND THEN RAISE EXCEPTION 'Cruce fuera de Copa de Leyendas: %', item.id; END IF;
    IF item.leyendas_home_slot IS NULL OR item.leyendas_away_slot IS NULL OR
       (existing.leyendas_home_slot IS NOT NULL AND existing.leyendas_home_slot IS DISTINCT FROM item.leyendas_home_slot) OR
       (existing.leyendas_away_slot IS NOT NULL AND existing.leyendas_away_slot IS DISTINCT FROM item.leyendas_away_slot)
      THEN RAISE EXCEPTION 'No se puede cambiar la identidad del cruce %', item.id; END IF;
    IF existing.home_team_code IS DISTINCT FROM item.home_team_code OR existing.away_team_code IS DISTINCT FROM item.away_team_code THEN
      IF existing.status NOT IN ('SCHEDULED','POSTPONED') OR existing.home_score IS NOT NULL OR existing.away_score IS NOT NULL
        OR existing.played_at IS NOT NULL OR existing.esms_source IS NOT NULL
        OR existing.leyendas_winner_team_code IS NOT NULL
        OR existing.home_no_show OR existing.away_no_show
        OR existing.stt_home_score IS NOT NULL OR existing.stt_away_score IS NOT NULL
        OR EXISTS (SELECT 1 FROM public.match_player_stats s WHERE s.match_id = item.id)
      THEN RAISE EXCEPTION 'Cruce protegido por resultados o estadísticas: %', item.id; END IF;
    END IF;
    UPDATE public.matches SET home_team_code = item.home_team_code, away_team_code = item.away_team_code,
      leyendas_home_slot = item.leyendas_home_slot, leyendas_away_slot = item.leyendas_away_slot
      WHERE id = item.id AND competition_id = p_competition_id;
  END LOOP;
  RETURN true;
END;
$$;

REVOKE ALL ON FUNCTION public.leyendas_r20_snapshot(uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.leyendas_r20_apply(uuid,jsonb,jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.leyendas_r20_snapshot(uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.leyendas_r20_apply(uuid,jsonb,jsonb) TO service_role;

-- Impide registrar marcadores en cruces provisionales nuevos. No modifica
-- los resultados preexistentes y no actúa en ninguna otra competición.
CREATE OR REPLACE FUNCTION public.leyendas_r20_guard_result()
RETURNS trigger LANGUAGE plpgsql SET search_path = public, pg_temp AS $$
BEGIN
  IF NEW.status = 'PLAYED'
     AND EXISTS (SELECT 1 FROM public.competitions c WHERE c.id = NEW.competition_id AND lower(btrim(c.name)) = 'copa de leyendas')
     AND (NOT EXISTS (SELECT 1 FROM public.competition_teams t WHERE t.competition_id = NEW.competition_id AND t.team_code = NEW.home_team_code)
       OR NOT EXISTS (SELECT 1 FROM public.competition_teams t WHERE t.competition_id = NEW.competition_id AND t.team_code = NEW.away_team_code))
  THEN RAISE EXCEPTION 'No se puede guardar un resultado de Copa de Leyendas con plazas provisionales'; END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS trg_leyendas_r20_guard_result ON public.matches;
CREATE TRIGGER trg_leyendas_r20_guard_result BEFORE INSERT OR UPDATE OF status, home_score, away_score ON public.matches
FOR EACH ROW EXECUTE FUNCTION public.leyendas_r20_guard_result();

-- Protege frente a una importación iniciada antes de que cambie un clasificado.
CREATE OR REPLACE FUNCTION public.leyendas_r20_guard_stats()
RETURNS trigger LANGUAGE plpgsql SET search_path = public, pg_temp AS $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM public.matches m JOIN public.competitions c ON c.id = m.competition_id
      WHERE m.id = NEW.match_id AND lower(btrim(c.name)) = 'copa de leyendas'
      AND upper(NEW.team_code) NOT IN (upper(m.home_team_code), upper(m.away_team_code))
  ) THEN RAISE EXCEPTION 'Los equipos del cruce cambiaron antes de importar las estadísticas'; END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS trg_leyendas_r20_guard_stats ON public.match_player_stats;
CREATE TRIGGER trg_leyendas_r20_guard_stats BEFORE INSERT OR UPDATE OF match_id, team_code ON public.match_player_stats
FOR EACH ROW EXECUTE FUNCTION public.leyendas_r20_guard_stats();
-- Un desempate es un dato oficial separado del marcador y de las estadísticas.
-- Si posteriormente cambia el resultado, se invalida el desempate anterior.
CREATE OR REPLACE FUNCTION public.leyendas_r20_guard_winner()
RETURNS trigger LANGUAGE plpgsql SET search_path = public, pg_temp AS $$
BEGIN
  IF TG_OP = 'UPDATE' THEN
    IF NEW.status IS DISTINCT FROM OLD.status OR NEW.home_score IS DISTINCT FROM OLD.home_score
      OR NEW.away_score IS DISTINCT FROM OLD.away_score OR NEW.home_team_code IS DISTINCT FROM OLD.home_team_code
      OR NEW.away_team_code IS DISTINCT FROM OLD.away_team_code THEN
      NEW.leyendas_winner_team_code := NULL;
    END IF;
  END IF;
  IF NEW.leyendas_winner_team_code IS NOT NULL AND (
    NEW.status <> 'PLAYED' OR NEW.home_score IS NULL OR NEW.away_score IS NULL OR NEW.home_score <> NEW.away_score
    OR NEW.leyendas_winner_team_code NOT IN (NEW.home_team_code, NEW.away_team_code)
    OR NOT EXISTS (SELECT 1 FROM public.competitions c JOIN public.competition_rounds r ON r.competition_id = c.id
        WHERE c.id = NEW.competition_id AND lower(btrim(c.name)) = 'copa de leyendas'
          AND r.id = NEW.round_id AND r.stage IN ('ROUND_OF_16','QUARTERFINAL','SEMIFINAL','FINAL'))
  ) THEN RAISE EXCEPTION 'Desempate de Copa de Leyendas no válido'; END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS trg_leyendas_r20_guard_winner ON public.matches;
CREATE TRIGGER trg_leyendas_r20_guard_winner BEFORE INSERT OR UPDATE OF
  status, home_score, away_score, home_team_code, away_team_code, home_no_show, away_no_show, leyendas_winner_team_code
ON public.matches FOR EACH ROW EXECUTE FUNCTION public.leyendas_r20_guard_winner();
-- Importación ESMS atómica, solo para Leyendas. Las demás competiciones
-- conservan su flujo existente. Respeta el trigger NP y el marcador bruto.
CREATE OR REPLACE FUNCTION public.leyendas_r20_import(
  p_match_id uuid, p_home text, p_away text, p_home_score integer,
  p_away_score integer, p_source text, p_rows jsonb
) RETURNS void LANGUAGE plpgsql SET search_path = public, pg_temp AS $$
DECLARE m public.matches%ROWTYPE;
BEGIN
  LOCK TABLE public.matches IN ROW EXCLUSIVE MODE;
  SELECT x.* INTO m FROM public.matches x JOIN public.competitions c ON c.id = x.competition_id
    WHERE x.id = p_match_id AND lower(btrim(c.name)) = 'copa de leyendas' FOR UPDATE OF x;
  IF NOT FOUND OR m.home_team_code IS DISTINCT FROM p_home OR m.away_team_code IS DISTINCT FROM p_away
    THEN RAISE EXCEPTION 'El partido de Copa de Leyendas ha cambiado'; END IF;
  IF p_home_score IS NULL OR p_away_score IS NULL OR p_home_score < 0 OR p_away_score < 0
    OR jsonb_typeof(p_rows) IS DISTINCT FROM 'array' OR jsonb_array_length(p_rows) = 0
    THEN RAISE EXCEPTION 'Resultado o estadísticas no válidos'; END IF;
  IF EXISTS (SELECT 1 FROM jsonb_populate_recordset(NULL::public.match_player_stats,p_rows) s
    WHERE s.match_id IS DISTINCT FROM p_match_id OR upper(s.team_code) NOT IN (upper(p_home),upper(p_away)))
    THEN RAISE EXCEPTION 'Estadísticas de un partido diferente'; END IF;
  UPDATE public.matches SET home_score = p_home_score, away_score = p_away_score, status = 'PLAYED',
    played_at = now(), esms_source = p_source, updated_at = now() WHERE id = p_match_id;
  DELETE FROM public.match_player_stats WHERE match_id = p_match_id;
  INSERT INTO public.match_player_stats (
    match_id, player_id, team_code, esms_name, participated, came_on_as_sub, minutes, mom,
    saves, conceded, tackles, key_passes, shots, goals, assists, dp, injury,
    kab_delta, tab_delta, pab_delta, sab_delta, reserved_value, fitness, source_file, imported_at
  ) SELECT p_match_id, s.player_id, s.team_code, s.esms_name, s.participated, s.came_on_as_sub, s.minutes, s.mom,
    s.saves, s.conceded, s.tackles, s.key_passes, s.shots, s.goals, s.assists, s.dp, s.injury,
    s.kab_delta, s.tab_delta, s.pab_delta, s.sab_delta, s.reserved_value, s.fitness, p_source, now()
    FROM jsonb_populate_recordset(NULL::public.match_player_stats,p_rows) s;
END;
$$;
REVOKE ALL ON FUNCTION public.leyendas_r20_import(uuid,text,text,integer,integer,text,jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.leyendas_r20_import(uuid,text,text,integer,integer,text,jsonb) TO service_role;
COMMIT;
