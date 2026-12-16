-- ESMS R21: migración autosuficiente sobre R19/R20.
-- Ejecutar solo en el Supabase de prueba verificado. Instala el trigger y
-- recupera automáticamente las ediciones activas (o creadas con resultados) de Copa de Leyendas.
-- No modifica fechas, IDs, resultados ni estadísticas de partidos existentes.
-- No volver a ejecutar el SQL de R20 después de R21.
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
  -- Serializa la validación con la reasignación de participantes; no afecta
  -- a importaciones de otras competiciones.
  PERFORM 1 FROM public.matches m JOIN public.competitions c ON c.id=m.competition_id
    WHERE m.id=NEW.match_id AND lower(btrim(c.name))='copa de leyendas' FOR KEY SHARE OF m;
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

-- R21: fuente única de clasificación; registro persistente de incidencias.
CREATE TABLE IF NOT EXISTS public.leyendas_r21_state (
  competition_id uuid PRIMARY KEY REFERENCES public.competitions(id) ON DELETE CASCADE,
  updated integer NOT NULL DEFAULT 0,
  champion text,
  notice text NOT NULL DEFAULT '',
  has_error boolean NOT NULL DEFAULT false,
  checked_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.leyendas_r21_state ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.leyendas_r21_state FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.leyendas_r21_state TO service_role;

-- Las clases se resuelven individualmente cuando sus 12 partidos oficiales
-- están completos, sin esperar a una clase ajena al cruce.
CREATE OR REPLACE FUNCTION public.leyendas_r21_class_ranking(p_competition_id uuid, p_class text)
RETURNS TABLE(team_code text, rank_position bigint)
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
WITH members AS (
  SELECT t.team_code FROM public.competition_teams t
  WHERE t.competition_id = p_competition_id
    AND upper(regexp_replace(btrim(t.group_name), '\s+', '', 'g')) IN ('CLASE' || upper(p_class), upper(p_class))
), fixtures AS (
  SELECT m.* FROM public.matches m JOIN public.competition_rounds r ON r.id = m.round_id
  WHERE m.competition_id = p_competition_id AND r.competition_id = p_competition_id
    AND r.stage = 'GROUP'
    AND (m.home_team_code IN (SELECT members.team_code FROM members) OR m.away_team_code IN (SELECT members.team_code FROM members))
), valid AS (
  SELECT (SELECT count(*) FROM members) = 4
    AND (SELECT count(*) FROM fixtures) = 12
    AND NOT EXISTS (
      SELECT 1 FROM members h CROSS JOIN members a
      WHERE h.team_code <> a.team_code AND
       (SELECT count(*) FROM fixtures f WHERE f.home_team_code = h.team_code AND f.away_team_code = a.team_code
         AND f.status = 'PLAYED' AND f.home_score IS NOT NULL AND f.away_score IS NOT NULL) <> 1
    ) AS complete
), side_scores AS (
  SELECT f.home_team_code AS code, f.away_team_code AS opponent,
    CASE WHEN f.home_score > f.away_score THEN c.points_win WHEN f.home_score = f.away_score THEN c.points_draw ELSE c.points_loss END AS pts,
    CASE WHEN f.home_no_show THEN 1 ELSE 0 END AS np, f.home_score AS gf, f.away_score AS ga
  FROM fixtures f JOIN public.competitions c ON c.id = f.competition_id
  WHERE f.status = 'PLAYED' AND f.home_score IS NOT NULL AND f.away_score IS NOT NULL
  UNION ALL
  SELECT f.away_team_code, f.home_team_code,
    CASE WHEN f.away_score > f.home_score THEN c.points_win WHEN f.home_score = f.away_score THEN c.points_draw ELSE c.points_loss END,
    CASE WHEN f.away_no_show THEN 1 ELSE 0 END, f.away_score, f.home_score
  FROM fixtures f JOIN public.competitions c ON c.id = f.competition_id
  WHERE f.status = 'PLAYED' AND f.home_score IS NOT NULL AND f.away_score IS NOT NULL
), totals AS (
  SELECT s.code, sum(s.pts) AS pts, sum(s.np) AS np, sum(s.gf)-sum(s.ga) AS dg, sum(s.gf) AS gf
  FROM side_scores s GROUP BY s.code
), direct AS (
  SELECT b.*, coalesce((SELECT sum(s.pts) FROM side_scores s JOIN totals o ON o.code = s.opponent
    WHERE s.code = b.code AND b.pts = o.pts AND b.np = o.np),0) AS h2h
  FROM totals b
)
SELECT d.code, row_number() OVER (ORDER BY d.pts DESC,d.np ASC,d.h2h DESC,d.dg DESC,d.gf DESC,d.code COLLATE "C")
FROM direct d CROSS JOIN valid v WHERE v.complete;
$$;

CREATE OR REPLACE FUNCTION public.leyendas_r21_sync(p_competition_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  comp public.competitions%ROWTYPE;
  m public.matches%ROWTYPE;
  locked_match public.matches%ROWTYPE;
  phase integer; tie integer; n integer;
  stage_name text; phase_label text; previous_label text;
  hs text; aws text; out_slot text; desired_home text; desired_away text;
  cls text; cindex integer; rank_row record; match_count integer;
  ids uuid[]; used uuid[] := ARRAY[]::uuid[];
  resolved jsonb := '{}'::jsonb; blocked jsonb := '{}'::jsonb;
  changed boolean; winner text; champion_code text;
  updated_count integer := 0; notices text[] := ARRAY[]::text[]; has_problem boolean := false;
BEGIN
  -- Toda escritura de resultados de una edición comparte este bloqueo.
  -- La consulta de los resultados se realiza una vez adquirido.
  PERFORM pg_advisory_xact_lock(hashtextextended('esms-leyendas-r21:' || p_competition_id::text,0));
  SELECT c.* INTO comp FROM public.competitions c
    WHERE c.id = p_competition_id AND lower(btrim(c.name)) = 'copa de leyendas';
  IF NOT FOUND THEN RAISE EXCEPTION 'No es Copa de Leyendas'; END IF;

  FOR cindex IN 1..8 LOOP
    cls := substr('ABCDEFGH',cindex,1);
    FOR rank_row IN SELECT * FROM public.leyendas_r21_class_ranking(p_competition_id,cls) r WHERE r.rank_position <= 2 LOOP
      resolved := resolved || jsonb_build_object(rank_row.rank_position::text || 'º Clase ' || cls,rank_row.team_code);
    END LOOP;
  END LOOP;
  IF NOT (resolved ? '1º Clase A' AND resolved ? '1º Clase B' AND resolved ? '1º Clase C' AND resolved ? '1º Clase D'
      AND resolved ? '1º Clase E' AND resolved ? '1º Clase F' AND resolved ? '1º Clase G' AND resolved ? '1º Clase H') THEN
    notices := array_append(notices,'Hay clases pendientes o con calendario incompleto; no se asignan nuevas plazas de esas clases.');
  END IF;

  FOR phase IN 1..4 LOOP
    stage_name := (ARRAY['ROUND_OF_16','QUARTERFINAL','SEMIFINAL','FINAL'])[phase];
    phase_label := (ARRAY['Octavos','Cuartos','Semifinal','Final'])[phase];
    n := (ARRAY[8,4,2,1])[phase];
    SELECT count(*) INTO match_count FROM public.matches x JOIN public.competition_rounds r ON r.id = x.round_id
      WHERE x.competition_id = p_competition_id AND r.competition_id = p_competition_id AND r.stage = stage_name;
    IF match_count <> n OR (SELECT count(*) FROM public.competition_rounds r WHERE r.competition_id = p_competition_id AND r.stage = stage_name) <> 1 THEN
      notices := array_append(notices, phase_label || ': número de cruces/rondas inesperado; conservados.');
      has_problem := true;
      FOR tie IN 1..n LOOP
        blocked := blocked || jsonb_build_object('Ganador ' || phase_label || ' ' || tie, true);
      END LOOP;
      CONTINUE;
    END IF;
    FOR tie IN 1..n LOOP
      out_slot := 'Ganador ' || phase_label || ' ' || tie;
      IF phase = 1 THEN
        hs := (CASE WHEN tie % 2 = 1 THEN '1' ELSE '2' END) || 'º Clase ' || substr('ACEG', (tie+1)/2,1);
        aws := (CASE WHEN tie % 2 = 1 THEN '2' ELSE '1' END) || 'º Clase ' || substr('BDFH', (tie+1)/2,1);
      ELSE
        previous_label := (ARRAY['Octavos','Cuartos','Semifinal'])[phase-1];
        hs := 'Ganador ' || previous_label || ' ' || (tie*2-1);
        aws := 'Ganador ' || previous_label || ' ' || (tie*2);
      END IF;
      -- Un conflicto solo impide avanzar en su rama, nunca en otras ramas.
      IF blocked ? hs OR blocked ? aws THEN
        blocked := blocked || jsonb_build_object(out_slot,true);
        CONTINUE;
      END IF;
      desired_home := coalesce(resolved ->> hs,hs);
      desired_away := coalesce(resolved ->> aws,aws);

      SELECT array_agg(x.id) INTO ids
        FROM public.matches x JOIN public.competition_rounds r ON r.id = x.round_id
        WHERE x.competition_id = p_competition_id AND r.competition_id = p_competition_id AND r.stage = stage_name
          AND NOT (x.id = ANY(used))
          AND (
            (lower(btrim(x.leyendas_home_slot)) = lower(hs) AND lower(btrim(x.leyendas_away_slot)) = lower(aws))
            OR (x.leyendas_home_slot IS NULL AND x.leyendas_away_slot IS NULL
              AND (lower(btrim(x.home_team_code)) = lower(hs) OR x.home_team_code = desired_home)
              AND (lower(btrim(x.away_team_code)) = lower(aws) OR x.away_team_code = desired_away))
          );

      IF coalesce(cardinality(ids),0) <> 1 THEN
        notices := array_append(notices, phase_label || ' ' || tie || ': identidad del cruce no inequívoca; no se adivina por orden de filas.');
        blocked := blocked || jsonb_build_object(out_slot,true);
        has_problem := true;
        CONTINUE;
      END IF;
      SELECT x.* INTO m FROM public.matches x WHERE x.id = ids[1];
      used := array_append(used,m.id);

      -- Si los octavos ya estaban inscritos en plazas inequívocas y una clase
      -- antigua aún no tiene todos sus resultados, no se borran esos clubes.
      -- Solo se mantiene el club de la clase correcta; nunca se inventa una plaza.
      IF phase = 1 THEN
        IF NOT (resolved ? hs) AND m.leyendas_home_slot IS NOT NULL
          AND EXISTS (SELECT 1 FROM public.competition_teams t WHERE t.competition_id = p_competition_id
            AND t.team_code = m.home_team_code AND upper(regexp_replace(btrim(t.group_name),'\s+','','g')) IN ('CLASE' || right(hs,1),right(hs,1)))
        THEN desired_home := m.home_team_code; END IF;
        IF NOT (resolved ? aws) AND m.leyendas_away_slot IS NOT NULL
          AND EXISTS (SELECT 1 FROM public.competition_teams t WHERE t.competition_id = p_competition_id
            AND t.team_code = m.away_team_code AND upper(regexp_replace(btrim(t.group_name),'\s+','','g')) IN ('CLASE' || right(aws,1),right(aws,1)))
        THEN desired_away := m.away_team_code; END IF;
      END IF;

      changed := m.home_team_code IS DISTINCT FROM desired_home OR m.away_team_code IS DISTINCT FROM desired_away;
      IF changed AND (
         m.status NOT IN ('SCHEDULED','POSTPONED') OR m.home_score IS NOT NULL OR m.away_score IS NOT NULL
         OR m.played_at IS NOT NULL OR m.esms_source IS NOT NULL OR m.leyendas_winner_team_code IS NOT NULL
         OR m.home_no_show OR m.away_no_show OR m.stt_home_score IS NOT NULL OR m.stt_away_score IS NOT NULL
         OR EXISTS (SELECT 1 FROM public.match_player_stats s WHERE s.match_id = m.id)
      ) THEN
        notices := array_append(notices, phase_label || ' ' || tie || ': cruce protegido por resultado o estadísticas; revisar el resultado anterior.');
        blocked := blocked || jsonb_build_object(out_slot,true);
        has_problem := true;
        CONTINUE;
      END IF;
      IF desired_home = desired_away THEN
        notices := array_append(notices, phase_label || ' ' || tie || ': los participantes coinciden; conservado.');
        blocked := blocked || jsonb_build_object(out_slot,true);
        has_problem := true;
        CONTINUE;
      END IF;
      IF changed OR m.leyendas_home_slot IS DISTINCT FROM hs OR m.leyendas_away_slot IS DISTINCT FROM aws THEN
        -- No bloqueamos todos los encuentros: un resultado concurrente en otra
        -- rama podrá terminar y su trigger volverá a calcular sobre datos frescos.
        BEGIN
          SELECT x.* INTO locked_match FROM public.matches x WHERE x.id=m.id FOR UPDATE NOWAIT;
          IF NOT FOUND OR locked_match IS DISTINCT FROM m OR
            (changed AND EXISTS (SELECT 1 FROM public.match_player_stats s WHERE s.match_id=m.id))
          THEN
            notices := array_append(notices,phase_label || ' ' || tie || ': hubo un cambio concurrente; cruce conservado.');
            blocked := blocked || jsonb_build_object(out_slot,true);
            has_problem := true;
            CONTINUE;
          END IF;
        EXCEPTION WHEN lock_not_available THEN
          notices := array_append(notices,phase_label || ' ' || tie || ': otra operación está modificando el cruce; conservado.');
          blocked := blocked || jsonb_build_object(out_slot,true);
          has_problem := true;
          CONTINUE;
        END;
        -- SQL UPDATE acotado: ningún resultado, fecha ni dato de ESMS se toca.
        UPDATE public.matches SET home_team_code = desired_home, away_team_code = desired_away,
          leyendas_home_slot = hs, leyendas_away_slot = aws
        WHERE id = m.id;
        updated_count := updated_count + 1;
      END IF;
      IF m.status = 'PLAYED' AND m.home_score IS NOT NULL AND m.away_score IS NOT NULL THEN
        IF desired_home = hs OR desired_away = aws
          OR NOT EXISTS (SELECT 1 FROM public.competition_teams t WHERE t.competition_id = p_competition_id AND t.team_code = desired_home)
          OR NOT EXISTS (SELECT 1 FROM public.competition_teams t WHERE t.competition_id = p_competition_id AND t.team_code = desired_away)
        THEN
          notices := array_append(notices,phase_label || ' ' || tie || ': marcador con plazas no resueltas; conservado.');
          blocked := blocked || jsonb_build_object(out_slot,true);
          has_problem := true;
          CONTINUE;
        END IF;
        winner := CASE WHEN m.home_score > m.away_score THEN desired_home
          WHEN m.away_score > m.home_score THEN desired_away
          WHEN m.leyendas_winner_team_code IN (desired_home,desired_away) THEN m.leyendas_winner_team_code ELSE NULL END;
        IF winner IS NULL THEN
          notices := array_append(notices,phase_label || ' ' || tie || ': empate, falta el vencedor oficial.');
        ELSIF phase = 4 THEN champion_code := winner;
        ELSE resolved := resolved || jsonb_build_object(out_slot,winner);
        END IF;
      END IF;
    END LOOP;
  END LOOP;
  IF champion_code IS NOT NULL THEN notices := array_append(notices,'Campeón: ' || champion_code); END IF;
  INSERT INTO public.leyendas_r21_state (competition_id,updated,champion,notice,has_error,checked_at)
    VALUES(p_competition_id,updated_count,champion_code,coalesce(array_to_string(notices,' '),''),has_problem,clock_timestamp())
    ON CONFLICT (competition_id) DO UPDATE SET updated=excluded.updated,champion=excluded.champion,
      notice=excluded.notice,has_error=excluded.has_error,checked_at=excluded.checked_at;
  RETURN jsonb_build_object('updated',updated_count,'champion',champion_code,
    'notice',coalesce(array_to_string(notices,' '),''),'has_error',has_problem);
END;
$$;

-- El trigger se ejecuta después de aplicar el resultado oficial (incluido NP).
-- No se llama de nuevo al modificar únicamente las plazas del siguiente cruce.
CREATE OR REPLACE FUNCTION public.leyendas_r21_after_result()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.competitions c WHERE c.id=NEW.competition_id AND lower(btrim(c.name))='copa de leyendas') THEN RETURN NEW; END IF;
  IF TG_OP='INSERT' THEN
    IF NEW.status <> 'PLAYED' THEN RETURN NEW; END IF;
  ELSE
    IF NEW.status IS NOT DISTINCT FROM OLD.status AND NEW.home_score IS NOT DISTINCT FROM OLD.home_score
      AND NEW.away_score IS NOT DISTINCT FROM OLD.away_score
      AND NEW.home_no_show IS NOT DISTINCT FROM OLD.home_no_show AND NEW.away_no_show IS NOT DISTINCT FROM OLD.away_no_show
      AND NEW.leyendas_winner_team_code IS NOT DISTINCT FROM OLD.leyendas_winner_team_code
    THEN RETURN NEW; END IF;
  END IF;
  BEGIN
    PERFORM public.leyendas_r21_sync(NEW.competition_id);
  EXCEPTION WHEN OTHERS THEN
    -- Si se presenta una incidencia imprevista, no se descarta un resultado
    -- válido. El subbloque revierte solamente los cambios de plazas.
    INSERT INTO public.leyendas_r21_state(competition_id,updated,champion,notice,has_error,checked_at)
      VALUES(NEW.competition_id,0,NULL,'Incidencia SQL: ' || SQLERRM,true,clock_timestamp())
      ON CONFLICT (competition_id) DO UPDATE SET updated=0,champion=NULL,notice=excluded.notice,has_error=true,checked_at=excluded.checked_at;
  END;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS trg_leyendas_r21_after_result ON public.matches;
CREATE TRIGGER trg_leyendas_r21_after_result
  AFTER INSERT OR UPDATE OF status,home_score,away_score,home_no_show,away_no_show,leyendas_winner_team_code
  ON public.matches FOR EACH ROW EXECUTE FUNCTION public.leyendas_r21_after_result();

-- Compatibilidad con la aplicación R20 durante la transición: su petición
-- antigua nunca puede sobrescribir un cuadro calculado por el trigger R21.
CREATE OR REPLACE FUNCTION public.leyendas_r20_apply(p_competition_id uuid,p_snapshot jsonb,p_updates jsonb)
RETURNS boolean LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  PERFORM public.leyendas_r21_sync(p_competition_id);
  RETURN true;
END;
$$;

REVOKE ALL ON FUNCTION public.leyendas_r21_class_ranking(uuid,text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.leyendas_r21_sync(uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.leyendas_r21_after_result() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.leyendas_r21_class_ranking(uuid,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.leyendas_r21_sync(uuid) TO service_role;

-- Recuperación histórica automática: ediciones activas o creadas con resultados, nunca finalizadas.
-- Se ejecuta una única vez al instalar/reinstalar la migración.
DO $$
DECLARE c record;
BEGIN
  FOR c IN SELECT id FROM public.competitions WHERE lower(btrim(name))='copa de leyendas' AND status IN ('DRAFT','ACTIVE')
    AND EXISTS (SELECT 1 FROM public.matches m WHERE m.competition_id=competitions.id AND (competitions.status='ACTIVE' OR m.status='PLAYED'))
  LOOP
    BEGIN
      PERFORM public.leyendas_r21_sync(c.id);
    EXCEPTION WHEN OTHERS THEN
      INSERT INTO public.leyendas_r21_state(competition_id,updated,champion,notice,has_error,checked_at)
      VALUES(c.id,0,NULL,'Incidencia en recuperación histórica: ' || SQLERRM,true,clock_timestamp())
      ON CONFLICT (competition_id) DO UPDATE SET updated=0,champion=NULL,notice=excluded.notice,has_error=true,checked_at=excluded.checked_at;
    END;
  END LOOP;
END;
$$;
COMMIT;
