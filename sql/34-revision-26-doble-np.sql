-- REVISION 26: doble NP universal. Requiere migraciones 19 y 33 (R21).
-- Ejecutar antes de desplegar R26. No modifica filas preexistentes.
BEGIN;

ALTER TABLE public.matches DROP CONSTRAINT IF EXISTS matches_only_one_no_show;

CREATE OR REPLACE FUNCTION public.apply_match_no_show_result()
RETURNS trigger LANGUAGE plpgsql SET search_path = public, pg_temp AS $$
DECLARE
  old_np boolean := false;
  score_changed boolean := false;
BEGIN
  IF TG_OP = 'UPDATE' THEN
    old_np := OLD.home_no_show OR OLD.away_no_show;
    score_changed := NEW.home_score IS DISTINCT FROM OLD.home_score
                     OR NEW.away_score IS DISTINCT FROM OLD.away_score;
  END IF;

  -- Al quitar la sanción, restaurar el resultado original cuando el formulario
  -- todavía contiene el marcador administrativo. Sin resultado, reabrir el partido.
  IF NOT NEW.home_no_show AND NOT NEW.away_no_show THEN
    IF old_np AND NOT score_changed THEN
      NEW.home_score := NEW.stt_home_score;
      NEW.away_score := NEW.stt_away_score;
      IF NEW.home_score IS NULL OR NEW.away_score IS NULL THEN
        NEW.home_score := NULL; NEW.away_score := NULL;
        NEW.status := 'SCHEDULED'; NEW.played_at := NULL;
      END IF;
    END IF;
    RETURN NEW;
  END IF;

  -- Conservar marcador no administrativo. No copiar 0-3/3-0/0-0 previamente
  -- impuestos al alternar las sanciones. Importadores guardan el STT explícitamente.
  IF NEW.home_score IS NOT NULL AND NEW.away_score IS NOT NULL THEN
    IF TG_OP = 'INSERT' OR NOT old_np OR score_changed THEN
      NEW.stt_home_score := NEW.home_score;
      NEW.stt_away_score := NEW.away_score;
    END IF;
  ELSIF TG_OP = 'UPDATE' AND NOT old_np AND OLD.home_score IS NOT NULL AND OLD.away_score IS NOT NULL THEN
    NEW.stt_home_score := OLD.home_score;
    NEW.stt_away_score := OLD.away_score;
  END IF;

  IF NEW.home_no_show AND NEW.away_no_show THEN
    NEW.home_score := 0; NEW.away_score := 0;
    NEW.status := 'PLAYED'; NEW.played_at := coalesce(NEW.played_at, now());
  ELSIF NEW.home_no_show THEN
    NEW.home_score := 0; NEW.away_score := 3;
  ELSE
    NEW.home_score := 3; NEW.away_score := 0;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_apply_match_no_show_result ON public.matches;
CREATE TRIGGER trg_apply_match_no_show_result
BEFORE INSERT OR UPDATE OF status, home_score, away_score, home_no_show, away_no_show
ON public.matches FOR EACH ROW EXECUTE FUNCTION public.apply_match_no_show_result();

-- Incluso al marcar desde el panel NP (sin actualizar explícitamente status),
-- el guard de Leyendas debe comprobar que las plazas están resueltas.
DROP TRIGGER IF EXISTS trg_leyendas_r20_guard_result ON public.matches;
CREATE TRIGGER trg_leyendas_r20_guard_result BEFORE INSERT OR UPDATE OF status, home_score, away_score, home_no_show, away_no_show
ON public.matches FOR EACH ROW EXECUTE FUNCTION public.leyendas_r20_guard_result();

CREATE OR REPLACE FUNCTION public.leyendas_r20_guard_winner()
RETURNS trigger LANGUAGE plpgsql SET search_path = public, pg_temp AS $$
BEGIN
  IF TG_OP = 'UPDATE' THEN
    IF NEW.status IS DISTINCT FROM OLD.status OR NEW.home_score IS DISTINCT FROM OLD.home_score
      OR NEW.away_score IS DISTINCT FROM OLD.away_score OR NEW.home_team_code IS DISTINCT FROM OLD.home_team_code
      OR NEW.away_team_code IS DISTINCT FROM OLD.away_team_code
      OR NEW.home_no_show IS DISTINCT FROM OLD.home_no_show OR NEW.away_no_show IS DISTINCT FROM OLD.away_no_show THEN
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
  UPDATE public.matches SET home_score = p_home_score, away_score = p_away_score,
    stt_home_score = p_home_score, stt_away_score = p_away_score, status = 'PLAYED',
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
    CASE WHEN f.home_no_show AND f.away_no_show THEN 0 WHEN f.home_score > f.away_score THEN c.points_win WHEN f.home_score = f.away_score THEN c.points_draw ELSE c.points_loss END AS pts,
    CASE WHEN f.home_no_show THEN 1 ELSE 0 END AS np, f.home_score AS gf, f.away_score AS ga
  FROM fixtures f JOIN public.competitions c ON c.id = f.competition_id
  WHERE f.status = 'PLAYED' AND f.home_score IS NOT NULL AND f.away_score IS NOT NULL
  UNION ALL
  SELECT f.away_team_code, f.home_team_code,
    CASE WHEN f.home_no_show AND f.away_no_show THEN 0 WHEN f.away_score > f.home_score THEN c.points_win WHEN f.home_score = f.away_score THEN c.points_draw ELSE c.points_loss END,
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
          notices := array_append(notices,phase_label || ' ' || tie || CASE WHEN m.home_no_show AND m.away_no_show THEN ': doble NP, pendiente de decisión administrativa.' ELSE ': empate, falta el vencedor oficial.' END);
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

COMMIT;
