import {test} from "node:test";
import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import {randomUUID} from "node:crypto";
const {PGlite}=await import(process.env.PGLITE_MODULE||"@electric-sql/pglite");
const read=p=>readFile(new URL("../"+p,import.meta.url),"utf8");
test("R26: migración PostgreSQL, doble NP, cambio de sanción, importación y clasificación",async()=>{
 const db=new PGlite(); const q=(s,a=[])=>db.query(s,a);
 const get=async id=>(await q("select * from public.matches where id=$1",[id])).rows[0];
 try{
  await db.exec("CREATE ROLE anon; CREATE ROLE authenticated; CREATE ROLE service_role; CREATE TABLE public.players(id uuid PRIMARY KEY);");
  await db.exec((await read("supabase/supabase-competitions.sql")).replace("CREATE EXTENSION IF NOT EXISTS pgcrypto;",""));
  await db.exec("ALTER TABLE public.competition_rounds ADD COLUMN stage text; ALTER TABLE public.competitions ADD COLUMN no_show_default_goals integer DEFAULT 3, ADD COLUMN no_show_keep_real_margin integer DEFAULT 3;");
  for(const p of ["sql/06-v31-18-no-presentado.sql","sql/19-v31-32-no-presentado-fijo-3-0.sql","supabase/supabase-match-player-stats-v3.sql","sql/33-revision-21-copa-leyendas-automatica.sql"])await db.exec(await read(p));
  const season=randomUUID(), comp=randomUUID(), mid=randomUUID(), hist=randomUUID();
  await q("insert into public.seasons(id,name) values($1,'Test')",[season]);
  await q("insert into public.competitions(id,season_id,name,slug,type,status) values($1,$2,'Test','test','LEAGUE','ACTIVE')",[comp,season]);
  await q("insert into public.matches(id,competition_id,home_team_code,away_team_code,scheduled_at) values($1,$2,'A','B','2027-01-20T12:00Z'),($3,$2,'C','D','2027-01-20T12:00Z')",[mid,comp,hist]);
  await q("update public.matches set status='PLAYED',home_score=2,away_score=1,away_no_show=true where id=$1",[hist]);
  const before=await get(hist);
  await db.exec(await read("sql/34-revision-26-doble-np.sql"));
  assert.deepEqual(await get(hist),before);
  await q("update public.matches set home_no_show=true,away_no_show=true where id=$1",[mid]);
  let m=await get(mid);
  assert.deepEqual([m.status,m.home_score,m.away_score,m.stt_home_score,m.stt_away_score],["PLAYED",0,0,null,null]);
  assert.equal(m.scheduled_at.toISOString(),"2027-01-20T12:00:00.000Z");
  await q("update public.matches set home_score=4,away_score=2,stt_home_score=4,stt_away_score=2,esms_source='test.stt' where id=$1",[mid]);
  m=await get(mid);assert.deepEqual([m.home_score,m.away_score,m.stt_home_score,m.stt_away_score],[0,0,4,2]);
  await q("update public.matches set home_no_show=false where id=$1",[mid]);
  m=await get(mid);assert.deepEqual([m.home_score,m.away_score,m.stt_home_score,m.stt_away_score],[3,0,4,2]);
  await q("update public.matches set away_no_show=false where id=$1",[mid]);
  m=await get(mid);assert.deepEqual([m.home_score,m.away_score],[4,2]);
  // New unplayed fixture: clearing double NP produces a pending fixture again.
  const blank=randomUUID();
  await q("insert into public.matches(id,competition_id,home_team_code,away_team_code,home_no_show,away_no_show) values($1,$2,'A','C',true,true)",[blank,comp]);
  await q("update public.matches set home_no_show=false,away_no_show=false where id=$1",[blank]);
  m=await get(blank);assert.deepEqual([m.status,m.home_score,m.away_score],["SCHEDULED",null,null]);
  // SQL ranking: 4 clubs, six home/away rounds. A/B draw double NP, all others ordinary draws.
  const cup=randomUUID(), round=randomUUID();
  await q("insert into public.competitions(id,season_id,name,slug,type,status) values($1,$2,'Copa de Leyendas','leyendas','GROUPS_KNOCKOUT','DRAFT')",[cup,season]);
  await q("insert into public.competition_rounds(id,competition_id,number,name,stage) values($1,$2,1,'Grupo','GROUP')",[round,cup]);
  const codes=["A","B","C","D"];
  for(const t of codes)await q("insert into public.competition_teams(competition_id,team_code,group_name) values($1,$2,'Clase A')",[cup,t]);
  for(const h of codes)for(const a of codes)if(h!==a){
   const both=h==="A"&&a==="B";
   await q("insert into public.matches(competition_id,round_id,home_team_code,away_team_code,status,home_score,away_score,home_no_show,away_no_show) values($1,$2,$3,$4,'PLAYED',0,0,$5,$5)",[cup,round,h,a,both]);
  }
  assert.deepEqual((await q("select team_code from public.leyendas_r21_class_ranking($1,'A') order by rank_position",[cup])).rows.map(r=>r.team_code),["C","D","A","B"]);
 }finally{await db.close()}
});
