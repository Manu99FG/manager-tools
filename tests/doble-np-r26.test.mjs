import { test } from "node:test";
import assert from "node:assert/strict";
import {registerHooks} from "node:module";
registerHooks({resolve(s,c,next){return next(s==="./standings-ranking"?s+".ts":s,c)}});
const {buildStandings}=await import("../lib/competition-standings.ts");
const {rankStandings}=await import("../lib/standings-ranking.ts");
const competition={points_win:3,points_draw:1,points_loss:2};
const teams=["A","B"].map(team_code=>({team_code}));
const match=(h,a,hn=false,an=false,status="PLAYED")=>({home_team_code:"A",away_team_code:"B",home_score:h,away_score:a,home_no_show:hn,away_no_show:an,status});
test("Doble NP: ningún punto incluso cuando la derrota da puntos; ambos PJ, P, NP",()=>{
 const rows=buildStandings(competition,teams,[match(0,0,true,true)]);
 for(const r of rows) assert.deepEqual([r.points,r.noPresented,r.played,r.lost,r.drawn,r.goalsFor,r.goalsAgainst],[0,1,1,1,0,0,0]);
});
test("Empate ordinario y NP único conservan reglas",()=>{
 const a=buildStandings(competition,teams,[match(0,0)]);
 assert.deepEqual(a.map(r=>[r.points,r.drawn,r.noPresented]),[[1,1,0],[1,1,0]]);
 const b=buildStandings(competition,teams,[match(0,3,true,false)]);
 assert.deepEqual(b.map(r=>[r.teamCode,r.points,r.noPresented]),[["B",3,0],["A",2,1]]);
});
test("No contabiliza NP doble no jugado",()=>{
 for(const r of buildStandings(competition,teams,[match(0,0,true,true,"SCHEDULED")])) assert.equal(r.played,0);
});
test("Desempate directo no añade punto de empate por doble NP",()=>{
 const rows=["A","B","C"].map(teamCode=>({teamCode,points:3,noPresented:1,goalDifference:0,goalsFor:0}));
 const m=(homeTeamCode,awayTeamCode,homeNoShow=false,awayNoShow=false)=>({homeTeamCode,awayTeamCode,homeScore:0,awayScore:0,homeNoShow,awayNoShow,status:"PLAYED"});
 assert.deepEqual(rankStandings(rows,[m("A","B",true,true),m("B","C")],{win:3,draw:1,loss:0}).map(r=>r.teamCode),["B","C","A"]);
});
