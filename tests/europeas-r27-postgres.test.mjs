import {test} from "node:test";
import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import {randomUUID} from "node:crypto";
const {PGlite}=await import(process.env.PGLITE_MODULE||"@electric-sql/pglite");
const read=p=>readFile(new URL("../"+p,import.meta.url),"utf8");
test("R27: tres copas, ida/vuelta, recuperación, global, desempates y protección",async()=>{
 const db=new PGlite(),q=(s,a=[])=>db.query(s,a);
 const get=async id=>(await q("select * from public.matches where id=$1",[id])).rows[0];
 const state=async id=>(await q("select * from public.european_r27_state where competition_id=$1",[id])).rows[0];
 const play=(id,h,a)=>q("update public.matches set status='PLAYED',home_score=$2,away_score=$3,played_at=coalesce(played_at,now()) where id=$1",[id,h,a]);
 try {
  await db.exec("CREATE ROLE anon; CREATE ROLE authenticated; CREATE ROLE service_role; CREATE TABLE public.players(id uuid PRIMARY KEY);");
  await db.exec((await read("supabase/supabase-competitions.sql")).replace("CREATE EXTENSION IF NOT EXISTS pgcrypto;",""));
  await db.exec("ALTER TABLE public.competition_rounds ADD COLUMN stage text; ALTER TABLE public.competitions ADD COLUMN no_show_default_goals integer DEFAULT 3, ADD COLUMN no_show_keep_real_margin integer DEFAULT 3;");
  for(const p of ["sql/06-v31-18-no-presentado.sql","sql/19-v31-32-no-presentado-fijo-3-0.sql","supabase/supabase-match-player-stats-v3.sql","sql/33-revision-21-copa-leyendas-automatica.sql","sql/34-revision-26-doble-np.sql"]) await db.exec(await read(p));
  const season=randomUUID(),src=randomUUID();
  await q("insert into public.seasons(id,name) values($1,'Temporada')",[season]);
  await q("insert into public.competitions(id,season_id,name,slug,type,status) values($1,$2,'Copa Intercontinental','intercontinental','GROUPS','FINISHED')",[src,season]);
  for(const g of "ABCD")for(let i=1;i<=8;i++)await q("insert into public.competition_teams(competition_id,team_code,group_name) values($1,$2,$3)",[src,g+i,"Grupo "+g]);
  async function fixture(name,prefix){
   const id=randomUUID(),m={};
   await q("insert into public.competitions(id,season_id,name,slug,type,status) values($1,$2,$3,$4,'CUP','ACTIVE')",[id,season,name,id]);
   for(const g of "ABCD")for(let i=prefix;i<=prefix+1;i++)await q("insert into public.competition_teams(competition_id,team_code) values($1,$2)",[id,g+i]);
   const quarters=[["B"+(prefix+1),"A"+prefix],["A"+(prefix+1),"B"+prefix],["D"+(prefix+1),"C"+prefix],["C"+(prefix+1),"D"+prefix]];
   const semis=[["Ganador Cuartos 1","Ganador Cuartos 2"],["Ganador Cuartos 3","Ganador Cuartos 4"]];
   const reverse=l=>l.map(([h,a])=>[a,h]);
   const rounds=[["Cuartos de final - ida","QUARTERFINAL",quarters],["Cuartos de final - vuelta","QUARTERFINAL",reverse(quarters)],["Semifinales - ida","SEMIFINAL",semis],["Semifinales - vuelta","SEMIFINAL",reverse(semis)],["Final","FINAL",[["Ganador Semifinal 1","Ganador Semifinal 2"]]]];
   for(const [j,[name,stage,pairs]] of rounds.entries()){
    const rid=randomUUID();await q("insert into public.competition_rounds(id,competition_id,number,name,stage) values($1,$2,$3,$4,$5)",[rid,id,j+1,name,stage]);
    for(const [i,[h,a]] of [...pairs.entries()].reverse()){
     const mid=randomUUID();m[j+"-"+i]=mid;
     await q("insert into public.matches(id,competition_id,round_id,home_team_code,away_team_code,scheduled_at) values($1,$2,$3,$4,$5,'2027-01-20T12:00Z')",[mid,id,rid,h,a]);
    }
   }
   return {id,m,prefix};
  }
  const cups=[];
  for(const [n,p] of [["Champions League",1],["Conference League",3],["Copa Intertoto",5]])cups.push(await fixture(n,p));
  for(const {m} of cups){await play(m["0-0"],2,0);await play(m["1-0"],1,0); await q("insert into public.match_player_stats(match_id,team_code,esms_name,goals) values($1,$2,'Jugador',1)",[m["0-0"],(await get(m["0-0"])).home_team_code]);}
  const before=await get(cups[0].m["0-0"]);
  await db.exec(await read("sql/35-revision-27-europeas-automaticas.sql"));
  assert.deepEqual(await get(cups[0].m["0-0"]),before);
  for(const {id,m,prefix} of cups){
   let st=await state(id); assert.equal(st.has_error,false,st.notice);
   assert.equal((await get(m["2-0"])).home_team_code,"B"+(prefix+1));
   assert.equal((await get(m["3-0"])).away_team_code,"B"+(prefix+1));
   assert.equal((await get(m["2-0"])).away_team_code,"Ganador Cuartos 2");
   await play(m["0-1"],1,0);
   assert.equal((await get(m["2-0"])).away_team_code,"Ganador Cuartos 2");
   // Global 2-2: away goals favor B, but only explicit selection advances.
   await play(m["1-1"],2,1);
   st=await state(id);assert.equal(st.has_error,false,st.notice);
   let d=st.decisions.find(x=>x.stage==="QUARTERFINAL"&&x.tie===2);
   assert.deepEqual([d.homeGoals,d.awayGoals,d.winner],[2,2,null]);
   const winner="A"+(prefix+1);
   await q("select public.european_r27_choose($1,$2,$3,$4,$5)",[id,d.stage,d.tie,d.signature,winner]);
   assert.equal((await get(m["2-0"])).away_team_code,winner);
   assert.equal((await get(m["3-0"])).home_team_code,winner);
   // Rest of quarters + semifinals, final.
   const third=await get(m["0-2"]);
   await q("update public.matches set away_no_show=true where id=$1",[third.id]);
   const stat={match_id:third.id,player_id:null,team_code:third.home_team_code,esms_name:"Importado",participated:1,came_on_as_sub:0,minutes:90,mom:0,saves:0,conceded:0,tackles:0,key_passes:0,shots:1,goals:0,assists:0,dp:0,injury:0,kab_delta:0,tab_delta:0,pab_delta:0,sab_delta:0,reserved_value:-999,fitness:100};
   await q("select public.european_r27_import($1,$2,$3,0,4,'prueba.stt',$4::jsonb)",[third.id,third.home_team_code,third.away_team_code,JSON.stringify([stat])]);
   const imported=await get(third.id);assert.deepEqual([imported.home_score,imported.away_score,imported.stt_away_score],[3,0,4]);
   await play(m["1-2"],0,1);
   await q("update public.matches set home_no_show=true,away_no_show=true where id=$1",[m["0-3"]]);
   await play(m["1-3"],0,1);
   await play(m["2-0"],1,0);await play(m["3-0"],0,1);
   await play(m["2-1"],0,1);await play(m["3-1"],1,0);
   assert.equal((await get(m["4-0"])).home_team_code,"B"+(prefix+1));
   assert.equal((await get(m["4-0"])).away_team_code,"C"+(prefix+1));
   await play(m["4-0"],1,1);
   d=(await state(id)).decisions.find(x=>x.stage==="FINAL");
   await q("select public.european_r27_choose($1,$2,$3,$4,$5)",[id,d.stage,d.tie,d.signature,d.home]);
   assert.equal((await state(id)).champion,d.home);
   // Already played semifinals are protected if a previous result changes.
   const old=await get(m["2-0"]);
   await play(m["1-0"],4,0);
   assert.equal((await state(id)).has_error,true);assert.deepEqual(await get(m["2-0"]),old);
   assert.equal((await get(m["4-0"])).scheduled_at.toISOString(),"2027-01-20T12:00:00.000Z");
  }
  assert.equal((await q("select count(*)::int as n from public.match_player_stats")).rows[0].n,6);
 } finally {await db.close()}
});
