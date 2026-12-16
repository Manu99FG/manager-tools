-- R27 · Champions, Conference e Intertoto. Requiere R26.
-- Solo recupera plazas de partidos no disputados; no recrea calendarios.
BEGIN;
CREATE OR REPLACE FUNCTION public.european_r27_is_cup(n text)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
 SELECT lower(btrim(n)) IN ('champions league','conference league','copa intertoto','intertoto');
$$;
CREATE TABLE IF NOT EXISTS public.european_r27_ties (
 competition_id uuid NOT NULL REFERENCES public.competitions(id) ON DELETE CASCADE,
 stage text NOT NULL CHECK(stage IN ('QUARTERFINAL','SEMIFINAL','FINAL')),
 tie_no integer NOT NULL,
 first_id uuid NOT NULL UNIQUE REFERENCES public.matches(id) ON DELETE CASCADE,
 second_id uuid UNIQUE REFERENCES public.matches(id) ON DELETE CASCADE,
 override_team text, override_signature text,
 PRIMARY KEY(competition_id,stage,tie_no),
 CHECK(first_id IS DISTINCT FROM second_id)
);
CREATE TABLE IF NOT EXISTS public.european_r27_state (
 competition_id uuid PRIMARY KEY REFERENCES public.competitions(id) ON DELETE CASCADE,
 updated integer NOT NULL DEFAULT 0, champion text, runner_up text, notice text NOT NULL DEFAULT '',
 has_error boolean NOT NULL DEFAULT false, decisions jsonb NOT NULL DEFAULT '[]',
 checked_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.european_r27_state ADD COLUMN IF NOT EXISTS runner_up text;
ALTER TABLE public.european_r27_ties ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.european_r27_state ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.european_r27_ties,public.european_r27_state FROM PUBLIC,anon,authenticated;
GRANT SELECT ON public.european_r27_ties,public.european_r27_state TO service_role;

-- La numeración original se identifica por el grupo de procedencia del club
-- (B-A, A-B, D-C, C-D), nunca por UUID ni orden de inserción.
CREATE OR REPLACE FUNCTION public.european_r27_group(p_cup uuid, p_code text)
RETURNS text LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
 SELECT CASE WHEN count(*)=1 THEN min(upper(regexp_replace(btrim(t.group_name),'^grupo\s*','','i'))) END
 FROM public.competitions c JOIN public.competitions src ON src.season_id=c.season_id
 JOIN public.competition_teams t ON t.competition_id=src.id AND t.team_code=p_code
 WHERE c.id=p_cup AND lower(btrim(src.name))='copa intercontinental'
 AND upper(regexp_replace(btrim(t.group_name),'^grupo\s*','','i')) IN ('A','B','C','D');
$$;
CREATE OR REPLACE FUNCTION public.european_r27_safe(m public.matches)
RETURNS boolean LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
 SELECT m.status IN ('SCHEDULED','POSTPONED') AND m.home_score IS NULL AND m.away_score IS NULL
 AND m.played_at IS NULL AND m.esms_source IS NULL AND NOT coalesce(m.home_no_show,false)
 AND NOT coalesce(m.away_no_show,false) AND m.stt_home_score IS NULL AND m.stt_away_score IS NULL
 AND NOT EXISTS(SELECT 1 FROM public.match_player_stats s WHERE s.match_id=m.id);
$$;
CREATE OR REPLACE FUNCTION public.european_r27_signature(a public.matches,b public.matches)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
 SELECT jsonb_build_array(a.id,a.home_team_code,a.away_team_code,a.status,a.home_score,a.away_score,a.home_no_show,a.away_no_show,
 b.id,b.home_team_code,b.away_team_code,b.status,b.home_score,b.away_score,b.home_no_show,b.away_no_show)::text;
$$;

CREATE OR REPLACE FUNCTION public.european_r27_sync(p_competition_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
 c public.competitions%ROWTYPE; t public.european_r27_ties%ROWTYPE;
 a public.matches%ROWTYPE; b public.matches%ROWTYPE; la public.matches%ROWTYPE; lb public.matches%ROWTYPE;
 stage_name text; label text; prev_label text; phase integer; n integer; i integer;
 r1 uuid; r2 uuid; ids uuid[]; candidates uuid[]; prefix integer; hslot text; aslot text; outslot text;
 hgroup text; agroup text; dh text; da text; resolved jsonb:='{}'; blocked jsonb:='{}';
 needs_change boolean; valid boolean; winner text; signature text; ch text; runner text; hg integer; ag integer;
 played boolean; changes integer:=0; notices text[]:=ARRAY[]::text[]; problem boolean:=false;
 decisions jsonb:='[]'; used uuid[]:=ARRAY[]::uuid[];
BEGIN
 PERFORM pg_advisory_xact_lock(hashtextextended('esms-european-r27:'||p_competition_id::text,0));
 SELECT * INTO c FROM public.competitions WHERE id=p_competition_id AND public.european_r27_is_cup(name);
 IF NOT FOUND THEN RAISE EXCEPTION 'No es una copa europea'; END IF;
 prefix:=CASE lower(btrim(c.name)) WHEN 'champions league' THEN 1 WHEN 'conference league' THEN 3 ELSE 5 END;
 FOR phase IN 1..3 LOOP
  stage_name:=(ARRAY['QUARTERFINAL','SEMIFINAL','FINAL'])[phase];
  label:=(ARRAY['Cuartos','Semifinal','Final'])[phase];
  n:=(ARRAY[4,2,1])[phase];
  r1:=NULL; r2:=NULL;
  SELECT array_agg(r.id) INTO ids FROM public.competition_rounds r WHERE r.competition_id=c.id AND r.stage=stage_name;
  IF cardinality(ids)=1 AND phase=3 THEN r1:=ids[1];
  ELSIF cardinality(ids)=2 AND phase<3 THEN
   SELECT array_agg(r.id) INTO candidates FROM public.competition_rounds r WHERE r.id=ANY(ids) AND r.name~*'\mida\M';
   IF cardinality(candidates)=1 THEN r1:=candidates[1]; END IF;
   SELECT array_agg(r.id) INTO candidates FROM public.competition_rounds r WHERE r.id=ANY(ids) AND r.name~*'\mvuelta\M';
   IF cardinality(candidates)=1 THEN r2:=candidates[1]; END IF;
  END IF;
  IF r1 IS NULL OR (phase<3 AND (r2 IS NULL OR r1=r2)) OR
    (SELECT count(*) FROM public.matches m WHERE m.competition_id=c.id AND m.round_id=r1)<>n OR
    (phase<3 AND (SELECT count(*) FROM public.matches m WHERE m.competition_id=c.id AND m.round_id=r2)<>n) THEN
   notices:=array_append(notices,label||': rondas o número de partidos inesperados; conservados.');
   problem:=true;
   FOR i IN 1..n LOOP blocked:=blocked||jsonb_build_object('Ganador '||label||' '||i,true); END LOOP;
   CONTINUE;
  END IF;
  FOR i IN 1..n LOOP
   outslot:='Ganador '||label||' '||i;
   IF phase=1 THEN
    hgroup:=substr('BADC',i,1); agroup:=substr('ABCD',i,1);
    hslot:=(prefix+1)::text||'º Grupo '||hgroup; aslot:=prefix::text||'º Grupo '||agroup;
    dh:=NULL; da:=NULL;
   ELSE
    prev_label:=(ARRAY['Cuartos','Semifinal'])[phase-1];
    hslot:='Ganador '||prev_label||' '||(i*2-1); aslot:='Ganador '||prev_label||' '||(i*2);
    IF blocked?hslot OR blocked?aslot THEN blocked:=blocked||jsonb_build_object(outslot,true); CONTINUE; END IF;
    dh:=coalesce(resolved->>hslot,hslot); da:=coalesce(resolved->>aslot,aslot);
   END IF;
   SELECT * INTO t FROM public.european_r27_ties e WHERE e.competition_id=c.id AND e.stage=stage_name AND e.tie_no=i;
   IF NOT FOUND THEN
    -- Recuperar identidad con plazas originales o participantes inequívocos.
    SELECT array_agg(m.id) INTO ids FROM public.matches m
     WHERE m.competition_id=c.id AND m.round_id=r1 AND NOT(m.id=ANY(used))
      AND NOT EXISTS(SELECT 1 FROM public.european_r27_ties e WHERE e.first_id=m.id)
      AND ((phase=1 AND
        (lower(btrim(m.home_team_code))=lower(hslot) OR public.european_r27_group(c.id,m.home_team_code)=hgroup)
        AND (lower(btrim(m.away_team_code))=lower(aslot) OR public.european_r27_group(c.id,m.away_team_code)=agroup))
       OR (phase>1 AND (m.home_team_code IN(hslot,dh)) AND (m.away_team_code IN(aslot,da))));
    IF coalesce(cardinality(ids),0)<>1 THEN
     notices:=array_append(notices,label||' '||i||': identidad del cruce no inequívoca; no se adivina la plaza.');
     problem:=true; blocked:=blocked||jsonb_build_object(outslot,true); CONTINUE;
    END IF;
    SELECT * INTO a FROM public.matches WHERE id=ids[1];
    b:=NULL;
    IF phase<3 THEN
     SELECT array_agg(m.id) INTO ids FROM public.matches m WHERE m.competition_id=c.id AND m.round_id=r2
      AND m.home_team_code=a.away_team_code AND m.away_team_code=a.home_team_code
      AND NOT EXISTS(SELECT 1 FROM public.european_r27_ties e WHERE e.second_id=m.id);
     IF coalesce(cardinality(ids),0)<>1 THEN
      notices:=array_append(notices,label||' '||i||': ida y vuelta no coinciden; conservadas.');
      problem:=true; blocked:=blocked||jsonb_build_object(outslot,true); CONTINUE;
     END IF;
     SELECT * INTO b FROM public.matches WHERE id=ids[1];
    END IF;
    INSERT INTO public.european_r27_ties(competition_id,stage,tie_no,first_id,second_id)
     VALUES(c.id,stage_name,i,a.id,b.id) RETURNING * INTO t;
   END IF;
   SELECT * INTO a FROM public.matches WHERE id=t.first_id;
   b:=NULL;
   IF t.second_id IS NOT NULL THEN SELECT * INTO b FROM public.matches WHERE id=t.second_id; END IF;
   used:=array_append(used,a.id);
   IF a.competition_id IS DISTINCT FROM c.id OR a.round_id IS DISTINCT FROM r1 OR
      (phase<3 AND (b.id IS NULL OR b.competition_id IS DISTINCT FROM c.id OR b.round_id IS DISTINCT FROM r2 OR
        b.home_team_code IS DISTINCT FROM a.away_team_code OR b.away_team_code IS DISTINCT FROM a.home_team_code)) OR
      (phase=3 AND b.id IS NOT NULL) THEN
    notices:=array_append(notices,label||' '||i||': identidad/localía no válida; conservada.');
    problem:=true; blocked:=blocked||jsonb_build_object(outslot,true); CONTINUE;
   END IF;
   IF phase=1 THEN
    -- Cuartos inscritos por la clasificación previa. Nunca reemplazar sus equipos.
    dh:=a.home_team_code; da:=a.away_team_code;
   END IF;
   needs_change:=a.home_team_code IS DISTINCT FROM dh OR a.away_team_code IS DISTINCT FROM da;
   IF dh=da OR (needs_change AND (NOT public.european_r27_safe(a) OR (phase<3 AND NOT public.european_r27_safe(b)))) THEN
    notices:=array_append(notices,label||' '||i||': cruce protegido por resultado, NP o estadísticas; revisar el resultado anterior.');
    problem:=true; blocked:=blocked||jsonb_build_object(outslot,true); CONTINUE;
   END IF;
   IF needs_change THEN
    BEGIN
     SELECT * INTO la FROM public.matches WHERE id=a.id FOR UPDATE NOWAIT;
     lb:=NULL;
     IF phase<3 THEN SELECT * INTO lb FROM public.matches WHERE id=b.id FOR UPDATE NOWAIT; END IF;
     IF la IS DISTINCT FROM a OR (phase<3 AND lb IS DISTINCT FROM b)
       OR NOT public.european_r27_safe(la) OR (phase<3 AND NOT public.european_r27_safe(lb)) THEN
      RAISE lock_not_available;
     END IF;
     UPDATE public.matches SET home_team_code=dh,away_team_code=da WHERE id=a.id;
     IF phase<3 THEN UPDATE public.matches SET home_team_code=da,away_team_code=dh WHERE id=b.id; END IF;
     changes:=changes+CASE WHEN phase<3 THEN 2 ELSE 1 END;
    EXCEPTION WHEN lock_not_available THEN
     notices:=array_append(notices,label||' '||i||': cambio concurrente; cruce conservado.');
     problem:=true; blocked:=blocked||jsonb_build_object(outslot,true); CONTINUE;
    END;
   END IF;
   played:=a.status='PLAYED' AND a.home_score IS NOT NULL AND a.away_score IS NOT NULL
      AND (phase=3 OR (b.status='PLAYED' AND b.home_score IS NOT NULL AND b.away_score IS NOT NULL));
   IF NOT played THEN CONTINUE; END IF;
   IF NOT EXISTS(SELECT 1 FROM public.competition_teams x WHERE x.competition_id=c.id AND x.team_code=dh)
      OR NOT EXISTS(SELECT 1 FROM public.competition_teams x WHERE x.competition_id=c.id AND x.team_code=da) THEN
    notices:=array_append(notices,label||' '||i||': resultado sin participantes inscritos; conservado.');
    problem:=true; blocked:=blocked||jsonb_build_object(outslot,true); CONTINUE;
   END IF;
   hg:=a.home_score+coalesce(b.away_score,0); ag:=a.away_score+coalesce(b.home_score,0);
   signature:=public.european_r27_signature(a,b);
   winner:=CASE WHEN hg>ag THEN dh WHEN ag>hg THEN da
     WHEN t.override_signature=signature AND t.override_team IN(dh,da) THEN t.override_team ELSE NULL END;
   IF hg=ag THEN
    decisions:=decisions||jsonb_build_array(jsonb_build_object('stage',stage_name,'tie',i,'home',dh,'away',da,
     'homeGoals',hg,'awayGoals',ag,'winner',winner,'signature',signature));
    IF winner IS NULL THEN notices:=array_append(notices,label||' '||i||': global empatado, confirmar vencedor oficial.'); END IF;
   END IF;
   IF winner IS NOT NULL THEN
    IF phase=3 THEN ch:=winner; runner:=CASE WHEN winner=dh THEN da ELSE dh END; ELSE resolved:=resolved||jsonb_build_object(outslot,winner); END IF;
   END IF;
  END LOOP;
 END LOOP;
 IF ch IS NOT NULL THEN notices:=array_append(notices,'Campeón: '||ch); END IF;
 INSERT INTO public.european_r27_state(competition_id,updated,champion,runner_up,notice,has_error,decisions,checked_at)
 VALUES(c.id,changes,ch,runner,coalesce(array_to_string(notices,' '),''),problem,decisions,clock_timestamp())
 ON CONFLICT(competition_id) DO UPDATE SET updated=excluded.updated,champion=excluded.champion,runner_up=excluded.runner_up,
 notice=excluded.notice,has_error=excluded.has_error,decisions=excluded.decisions,checked_at=excluded.checked_at;
 RETURN jsonb_build_object('updated',changes,'champion',ch,'runner_up',runner,'notice',coalesce(array_to_string(notices,' '),''),'has_error',problem,'decisions',decisions);
END;
$$;

-- Selección manual únicamente para un marcador global empatado, con identidad
-- y versión de resultado verificadas. No se altera el marcador.
CREATE OR REPLACE FUNCTION public.european_r27_choose(p_competition_id uuid,p_stage text,p_tie integer,p_signature text,p_team text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE result jsonb; choice jsonb;
BEGIN
 result:=public.european_r27_sync(p_competition_id);
 SELECT d INTO choice FROM jsonb_array_elements(result->'decisions') d
 WHERE d->>'stage'=p_stage AND (d->>'tie')::int=p_tie AND d->>'signature'=p_signature
   AND p_team IN(d->>'home',d->>'away');
 IF choice IS NULL THEN RAISE EXCEPTION 'El global no está empatado o el resultado cambió. Recarga la página.'; END IF;
 UPDATE public.european_r27_ties SET override_team=p_team,override_signature=p_signature
 WHERE competition_id=p_competition_id AND stage=p_stage AND tie_no=p_tie;
 RETURN public.european_r27_sync(p_competition_id);
END;
$$;

CREATE OR REPLACE FUNCTION public.european_r27_guard()
RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
 IF NEW.status='PLAYED' AND EXISTS(SELECT 1 FROM public.competitions c WHERE c.id=NEW.competition_id AND public.european_r27_is_cup(c.name))
 AND (NOT EXISTS(SELECT 1 FROM public.competition_teams t WHERE t.competition_id=NEW.competition_id AND t.team_code=NEW.home_team_code)
 OR NOT EXISTS(SELECT 1 FROM public.competition_teams t WHERE t.competition_id=NEW.competition_id AND t.team_code=NEW.away_team_code))
 THEN RAISE EXCEPTION 'No se puede registrar un resultado de una eliminatoria con plazas provisionales.'; END IF;
 RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS trg_european_r27_guard ON public.matches;
CREATE TRIGGER trg_european_r27_guard BEFORE INSERT OR UPDATE OF status,home_score,away_score,home_no_show,away_no_show
 ON public.matches FOR EACH ROW EXECUTE FUNCTION public.european_r27_guard();

CREATE OR REPLACE FUNCTION public.european_r27_after()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
BEGIN
 IF NOT EXISTS(SELECT 1 FROM public.competitions c WHERE c.id=NEW.competition_id AND public.european_r27_is_cup(c.name)) THEN RETURN NEW; END IF;
 IF TG_OP='INSERT' THEN IF NEW.status<>'PLAYED' THEN RETURN NEW; END IF;
 ELSIF NEW.status IS NOT DISTINCT FROM OLD.status AND NEW.home_score IS NOT DISTINCT FROM OLD.home_score
  AND NEW.away_score IS NOT DISTINCT FROM OLD.away_score AND NEW.home_no_show IS NOT DISTINCT FROM OLD.home_no_show
  AND NEW.away_no_show IS NOT DISTINCT FROM OLD.away_no_show THEN RETURN NEW;
 END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('esms-european-r27:'||NEW.competition_id::text,0));
 UPDATE public.european_r27_ties SET override_team=NULL,override_signature=NULL
 WHERE (first_id=NEW.id OR second_id=NEW.id) AND override_team IS NOT NULL;
 BEGIN PERFORM public.european_r27_sync(NEW.competition_id);
 EXCEPTION WHEN OTHERS THEN
  INSERT INTO public.european_r27_state(competition_id,notice,has_error)
  VALUES(NEW.competition_id,'Incidencia SQL: '||SQLERRM,true)
  ON CONFLICT(competition_id) DO UPDATE SET updated=0,champion=NULL,runner_up=NULL,notice=excluded.notice,has_error=true,decisions='[]',checked_at=clock_timestamp();
 END;
 RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS trg_european_r27_after ON public.matches;
CREATE TRIGGER trg_european_r27_after AFTER INSERT OR UPDATE OF status,home_score,away_score,home_no_show,away_no_show
 ON public.matches FOR EACH ROW EXECUTE FUNCTION public.european_r27_after();

CREATE OR REPLACE FUNCTION public.european_r27_import(
  p_match_id uuid, p_home text, p_away text, p_home_score integer,
  p_away_score integer, p_source text, p_rows jsonb
) RETURNS void LANGUAGE plpgsql SET search_path = public, pg_temp AS $$
DECLARE m public.matches%ROWTYPE;
BEGIN
  LOCK TABLE public.matches IN ROW EXCLUSIVE MODE;
  SELECT x.* INTO m FROM public.matches x JOIN public.competitions c ON c.id = x.competition_id
    WHERE x.id = p_match_id AND public.european_r27_is_cup(c.name) FOR UPDATE OF x;
  IF NOT FOUND OR m.home_team_code IS DISTINCT FROM p_home OR m.away_team_code IS DISTINCT FROM p_away
    THEN RAISE EXCEPTION 'El partido europeo ha cambiado'; END IF;
  IF p_home_score IS NULL OR p_away_score IS NULL OR p_home_score < 0 OR p_away_score < 0
    OR jsonb_typeof(p_rows) IS DISTINCT FROM 'array' OR jsonb_array_length(p_rows) = 0
    THEN RAISE EXCEPTION 'Resultado o estadísticas no válidos'; END IF;
  IF EXISTS (SELECT 1 FROM jsonb_populate_recordset(NULL::public.match_player_stats,p_rows) s
    WHERE s.match_id IS DISTINCT FROM p_match_id OR upper(s.team_code) NOT IN (upper(p_home),upper(p_away)))
    THEN RAISE EXCEPTION 'Estadísticas de un partido diferente'; END IF;
  UPDATE public.matches SET home_score = p_home_score, away_score = p_away_score,
    stt_home_score = p_home_score, stt_away_score = p_away_score, status = 'PLAYED',
    played_at = coalesce(played_at,now()), esms_source = p_source, updated_at = now() WHERE id = p_match_id;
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
REVOKE ALL ON FUNCTION public.european_r27_sync(uuid),public.european_r27_choose(uuid,text,integer,text,text),public.european_r27_import(uuid,text,text,integer,integer,text,jsonb),public.european_r27_after() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.european_r27_sync(uuid),public.european_r27_choose(uuid,text,integer,text,text),public.european_r27_import(uuid,text,text,integer,integer,text,jsonb) TO service_role;

-- Recuperación automática solo en ediciones activas; no se reescriben históricos finalizados.
DO $$
DECLARE c record;
BEGIN
 FOR c IN SELECT id FROM public.competitions WHERE status='ACTIVE' AND public.european_r27_is_cup(name) LOOP
  BEGIN PERFORM public.european_r27_sync(c.id);
  EXCEPTION WHEN OTHERS THEN
   INSERT INTO public.european_r27_state(competition_id,notice,has_error) VALUES(c.id,'Incidencia SQL: '||SQLERRM,true)
   ON CONFLICT(competition_id) DO UPDATE SET updated=0,champion=NULL,runner_up=NULL,notice=excluded.notice,has_error=true,decisions='[]',checked_at=clock_timestamp();
  END;
 END LOOP;
END;
$$;
COMMIT;
