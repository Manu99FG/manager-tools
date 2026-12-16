import { test } from "node:test";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { randomUUID } from "node:crypto";
const {PGlite} = await import(process.env.PGLITE_MODULE || "@electric-sql/pglite");
const root = new URL("../",import.meta.url);
const read = p => readFile(new URL(p,root),"utf8");
const {LEYENDAS_BRACKET} = await import("../lib/leyendas-bracket.ts");

test("R21: migración y trigger reales en PostgreSQL local",async t=>{
  const db=new PGlite();
  const q=(sql,args=[])=>db.query(sql,args);
  const exec=sql=>db.exec(sql);
  const one=async(sql,args=[]) => (await q(sql,args)).rows[0];
  const get=id=>one("select * from public.matches where id=$1",[id]);
  const state=id=>one("select * from public.leyendas_r21_state where competition_id=$1",[id]);
  const play=(id,h,a)=>q("update public.matches set status='PLAYED',home_score=$2,away_score=$3,played_at=now() where id=$1",[id,h,a]);
  try {
    await exec("CREATE ROLE anon; CREATE ROLE authenticated; CREATE ROLE service_role; CREATE TABLE public.players(id uuid PRIMARY KEY);");
    await exec((await read("supabase/supabase-competitions.sql")).replace("CREATE EXTENSION IF NOT EXISTS pgcrypto;",""));
    await exec("ALTER TABLE public.competition_rounds ADD COLUMN stage text; ALTER TABLE public.competitions ADD COLUMN no_show_default_goals integer DEFAULT 3, ADD COLUMN no_show_keep_real_margin integer DEFAULT 3;");
    await exec(await read("sql/06-v31-18-no-presentado.sql"));
    await exec(await read("sql/19-v31-32-no-presentado-fijo-3-0.sql"));
    await exec(await read("supabase/supabase-match-player-stats-v3.sql"));
    async function fixture(name,complete=true,history=false,status="ACTIVE"){
      const comp=randomUUID(), season=randomUUID();
      await q("insert into public.seasons(id,name) values($1,$2)",[season,season]);
      await q("insert into public.competitions(id,season_id,name,slug,type,status) values($1,$2,$3,$4,'GROUPS_KNOCKOUT',$5)",[comp,season,name,comp,status]);
      const rounds=[],matches={},groups={};
      const tuples=[];
      const make=(key,round,home,away,played,h=null,a=null)=>{
        const id=randomUUID(); matches[key]=id;
        tuples.push([id,comp,round,home,away,played?"PLAYED":"SCHEDULED",h,a,"2027-01-20T12:00:00Z",played?"2026-12-01T12:00:00Z":null]);
        return id;
      };
      for(let i=0;i<6;i++){
        const id=randomUUID();rounds.push(id);
        await q("insert into public.competition_rounds(id,competition_id,number,name,stage) values($1,$2,$3,$4,'GROUP')",[id,comp,i+1,"Jornada "+(i+1)]);
      }
      for(const c of "ABCDEFGH"){
        const codes=[1,2,3,4].map(n=>c+n); groups[c]=[];
        for(const code of codes) await q("insert into public.competition_teams(competition_id,team_code,group_name) values($1,$2,$3)",[comp,code,"Clase "+c]);
        const pairs=[[0,3,1,2],[0,2,3,1],[0,1,2,3]];
        for(let i=0;i<6;i++)for(let j=0;j<4;j+=2){
          let h=codes[pairs[i%3][j]], a=codes[pairs[i%3][j+1]];
          if(i>=3)[h,a]=[a,h];
          const played=complete || c!=="A" || i!==0 || j!==0;
          groups[c].push(make(c+i+j,rounds[i],h,a,played,played?(h<a?3:0):null,played?(h<a?0:3):null));
        }
      }
      for(const [p,phase] of LEYENDAS_BRACKET.entries()){
        const id=randomUUID();
        await q("insert into public.competition_rounds(id,competition_id,number,name,stage) values($1,$2,$3,$4,$5)",[id,comp,p+7,phase.label,phase.stage]);
        for(const [i,[hs,as]] of phase.slots.entries()){
          const slotReal=s=>s.at(-1)+s[0];
          const historic=history&&p===0;
          make(phase.stage+i,id,historic?slotReal(hs):hs,historic?slotReal(as):as,historic&&i===0,historic&&i===0?2:null,historic&&i===0?0:null);
        }
      }
      // Inserción en orden inverso: no permite inferir el cuadro por el orden de filas.
      for(const row of tuples.reverse())await q("insert into public.matches(id,competition_id,round_id,home_team_code,away_team_code,status,home_score,away_score,scheduled_at,played_at) values($1,$2,$3,$4,$5,$6,$7,$8,$9,$10)",row);
      return {comp,matches,groups};
    }
    const a=await fixture("Copa de Leyendas",true,true);
    const b=await fixture("Copa de Leyendas",false);
    const other=await fixture("Champions League",true,true);
    const old=await fixture("Copa de Leyendas",true,false,"FINISHED");
    const q0=a.matches.QUARTERFINAL0;
    const oct0=a.matches.ROUND_OF_160;
    const before=(await q("select id,scheduled_at,played_at,home_score,away_score from public.matches where competition_id=$1 order by id",[a.comp])).rows;
    await q("insert into public.match_player_stats(match_id,team_code,esms_name,goals) values($1,'A1','Jugador',2)",[oct0]);

    await t.test("instala SQL desde R19 y recupera histórico de octavos sin clic",async()=>{
      await exec(await read("sql/33-revision-21-copa-leyendas-automatica.sql"));
      const st=await state(a.comp);
      assert.equal(st?.has_error,false,st?.notice);
      assert.equal((await get(q0)).home_team_code,"A1");
      assert.equal((await get(q0)).away_team_code,"Ganador Octavos 2");
      assert.deepEqual((await q("select id,scheduled_at,played_at,home_score,away_score from public.matches where competition_id=$1 order by id",[a.comp])).rows,before);
      assert.equal((await one("select goals from public.match_player_stats where match_id=$1",[oct0])).goals,2);
      assert.equal((await get(other.matches.QUARTERFINAL0)).home_team_code,"Ganador Octavos 1");
      assert.equal(await state(other.comp),undefined);
      assert.equal(await state(old.comp),undefined);
    });
    await t.test("guardar resultado en SQL clasifica inmediatamente sin RPC de sincronización",async()=>{
      await play(a.matches.ROUND_OF_161,0,3);
      assert.equal((await get(q0)).away_team_code,"B1");
      assert.equal((await state(a.comp)).has_error,false);
    });
    await t.test("clases independientes: últimos resultados oficiales activan sus plazas",async()=>{
      assert.equal((await get(b.matches.ROUND_OF_160)).home_team_code,"1º Clase A");
      assert.equal((await get(b.matches.ROUND_OF_162)).home_team_code,"C1");
      const m=await get(b.groups.A[0]);
      await play(m.id,m.home_team_code<m.away_team_code?3:0,m.home_team_code<m.away_team_code?0:3);
      assert.equal((await get(b.matches.ROUND_OF_160)).home_team_code,"A1");
    });
    await t.test("importación STT atómica y marcador oficial NP avanzan",async()=>{
      const mid=a.matches.ROUND_OF_162, m=await get(mid);
      await q("update public.matches set away_no_show=true where id=$1",[mid]);
      const row={match_id:mid,player_id:null,team_code:m.home_team_code,esms_name:"Jugador",participated:1,came_on_as_sub:0,minutes:90,mom:0,saves:0,conceded:0,tackles:0,key_passes:0,shots:1,goals:0,assists:0,dp:0,injury:0,kab_delta:0,tab_delta:0,pab_delta:0,sab_delta:0,reserved_value:-999,fitness:100};
      await q("select public.leyendas_r20_import($1,$2,$3,0,4,'prueba.stt',$4::jsonb)",[mid,m.home_team_code,m.away_team_code,JSON.stringify([row])]);
      const played=await get(mid);
      assert.equal(played.home_score,3); assert.equal(played.away_score,0);
      assert.equal(played.stt_away_score,4);
      assert.equal((await get(a.matches.QUARTERFINAL1)).home_team_code,"C1");
      assert.equal((await one("select count(*)::int as n from public.match_player_stats where match_id=$1",[mid])).n,1);
    });
    await t.test("empate: espera ganador oficial y conserva marcador",async()=>{
      const mid=a.matches.ROUND_OF_163, m=await get(mid);
      await play(mid,2,2);
      assert.equal((await get(a.matches.QUARTERFINAL1)).away_team_code,"Ganador Octavos 4");
      await q("update public.matches set leyendas_winner_team_code=$2 where id=$1",[mid,m.away_team_code]);
      assert.equal((await get(a.matches.QUARTERFINAL1)).away_team_code,"D1");
      assert.equal((await get(mid)).away_score,2);
    });
    await t.test("corrección antes de disputar el siguiente partido",async()=>{
      await play(a.matches.ROUND_OF_161,3,0);
      assert.equal((await get(q0)).away_team_code,"A2");
      await play(a.matches.ROUND_OF_161,0,3);
      assert.equal((await get(q0)).away_team_code,"B1");
    });
    await t.test("conflicto en un cruce jugado no impide otras ramas",async()=>{
      await play(q0,2,0);
      await play(a.matches.ROUND_OF_161,3,0);
      assert.equal((await get(q0)).away_team_code,"B1");
      assert.equal((await state(a.comp)).has_error,true);
      await play(a.matches.ROUND_OF_164,2,0);
      await play(a.matches.ROUND_OF_165,2,0);
      assert.equal((await get(a.matches.QUARTERFINAL2)).home_team_code,"E1");
      assert.equal((await get(a.matches.QUARTERFINAL2)).away_team_code,"E2");
      // Restablecer el marcador anterior coherente permite avanzar otra vez.
      await play(a.matches.ROUND_OF_161,0,3);
      assert.equal((await state(a.comp)).has_error,false);
    });
    await t.test("flujo completo hasta final y campeón, sin regeneración",async()=>{
      await play(a.matches.ROUND_OF_166,2,0);await play(a.matches.ROUND_OF_167,2,0);
      for(let i=1;i<4;i++)await play(a.matches["QUARTERFINAL"+i],2,0);
      await play(a.matches.SEMIFINAL0,2,0);await play(a.matches.SEMIFINAL1,2,0);
      const f=await get(a.matches.FINAL0);
      assert.equal(f.home_team_code,"A1");assert.equal(f.away_team_code,"E1");
      await play(f.id,1,0);assert.equal((await state(a.comp)).champion,"A1");
      assert.equal((await one("select count(*)::int as n from matches where competition_id=$1",[a.comp])).n,111);
    });
    await t.test("reinstalación idempotente y RLS de diagnósticos",async()=>{
      await exec(await read("sql/33-revision-21-copa-leyendas-automatica.sql"));
      assert.equal((await state(a.comp)).champion,"A1");
      assert.equal((await state(a.comp)).updated,0);
      await exec("set role anon");
      await assert.rejects(q("select * from public.leyendas_r21_state"),/permission denied/);
      await assert.rejects(q("select public.leyendas_r21_sync($1)",[a.comp]),/permission denied/);
      await exec("reset role");
    });
  } finally {await db.close();}
});
