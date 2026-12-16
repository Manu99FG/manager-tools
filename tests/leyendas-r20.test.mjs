import { test } from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
registerHooks({resolve(specifier, context, next) {
  if (specifier === "./standings-ranking") return next(specifier + ".ts", context);
  return next(specifier, context);
}});
const { planLeyendas, LEYENDAS_BRACKET } = await import("../lib/leyendas-bracket.ts");
const { buildStandings } = await import("../lib/competition-standings.ts");
const plan = s => planLeyendas(s, buildStandings);
function fixture() {
  const snapshot = {competition: {points_win:3, points_draw:1, points_loss:0}, teams:[], rounds:[], matches:[]};
  const match = (id, round_id, home_team_code, away_team_code, played = false) => ({
    id, round_id, home_team_code, away_team_code, status:played ? "PLAYED" : "SCHEDULED",
    home_score:played ? 2 : null, away_score:played ? 0 : null,
    home_no_show:false, away_no_show:false, stt_home_score:null, stt_away_score:null,
    played_at:played ? "2026-11-01" : null, esms_source:null, scheduled_at:"2027-01-20",
    leyendas_home_slot:null, leyendas_away_slot:null,
  });
  for (let i=0;i<6;i++) snapshot.rounds.push({id:"g"+i,stage:"GROUP"});
  for (const c of "ABCDEFGH") {
    const codes=[1,2,3,4].map(n=>c+n);
    snapshot.teams.push(...codes.map(team_code=>({team_code,group_name:"Clase "+c})));
    const pairs = [[0,3,1,2],[0,2,3,1],[0,1,2,3]];
    for (let round=0;round<6;round++) {
      const pairsOfDay=pairs[round%3];
      for(let j=0;j<4;j+=2) {
        let h=codes[pairsOfDay[j]], a=codes[pairsOfDay[j+1]];
        if(round>=3) [h,a]=[a,h];
        let m=match(c+round+j,"g"+round,h,a,true);
        m.home_score=h<a?3:0; m.away_score=h<a?0:3;
        snapshot.matches.push(m);
      }
    }
  }
  for(const phase of LEYENDAS_BRACKET) {
    snapshot.rounds.push({id:phase.stage,stage:phase.stage});
    for(const [i,[h,a]] of phase.slots.entries()) snapshot.matches.push(match(phase.stage+i,phase.stage,h,a));
  }
  snapshot.matches.reverse(); // deliberadamente distinto del orden del cuadro
  return snapshot;
}
function apply(s,p=plan(s)){
  for(const update of p.updates) Object.assign(s.matches.find(m=>m.id===update.id),update);
  return p;
}
const get=(s,id)=>s.matches.find(m=>m.id===id);
function score(m,h,a){Object.assign(m,{status:"PLAYED",home_score:h,away_score:a,played_at:"2026-12-01"});}
test("clases incompletas: no adelanta equipos, persiste plazas",()=>{
  const s=fixture(); const m=get(s,"A00"); Object.assign(m,{status:"SCHEDULED",home_score:null,away_score:null,played_at:null});
  const p=apply(s); assert.equal(p.updates.length,15); assert.match(p.notices[0],/95\/96/);
  assert.equal(get(s,"ROUND_OF_160").home_team_code,"1º Clase A");
  assert.equal(plan(s).updates.length,0);
});
test("96 resultados -> octavos, cuartos, semifinal y final: conserva id, fechas, resultados",()=>{
 const s=fixture();
 const original=s.matches.map(({id,scheduled_at})=>({id,scheduled_at}));
 apply(s);
 assert.equal(get(s,"ROUND_OF_160").home_team_code,"A1");
 assert.equal(get(s,"ROUND_OF_160").away_team_code,"B2");
 assert.equal(get(s,"ROUND_OF_161").home_team_code,"A2");
 assert.equal(get(s,"ROUND_OF_161").away_team_code,"B1");
 for(let i=0;i<8;i++){score(get(s,"ROUND_OF_16"+i), i%2?0:3,i%2?2:0);apply(s);}
 assert.equal(get(s,"QUARTERFINAL0").home_team_code,"A1");
 assert.equal(get(s,"QUARTERFINAL0").away_team_code,"B1");
 for(let i=0;i<4;i++){score(get(s,"QUARTERFINAL"+i),2,0);apply(s);}
 assert.equal(get(s,"SEMIFINAL0").home_team_code,"A1");
 assert.equal(get(s,"SEMIFINAL0").away_team_code,"C1");
 for(let i=0;i<2;i++){score(get(s,"SEMIFINAL"+i),0,1);apply(s);}
 assert.equal(get(s,"FINAL0").home_team_code,"C1");
 assert.equal(get(s,"FINAL0").away_team_code,"G1");
 score(get(s,"FINAL0"),1,0);
 assert.equal(plan(s).champion,"C1");
 assert.equal(plan(s).updates.length,0);
 assert.deepEqual(s.matches.map(({id,scheduled_at})=>({id,scheduled_at})),original);
 assert.equal(s.matches.length,111);
});
test("recuperación histórica: equipos ya inscritos, con resultados y sin metadatos",()=>{
 const s=fixture();
 for(const m of s.matches.filter(m=>m.round_id==="ROUND_OF_16")) {
   const update=plan(s).updates.find(u=>u.id===m.id); // resolver a partir de resultados históricos
   m.home_team_code=update.home_team_code; m.away_team_code=update.away_team_code;
   score(m,2,0);
 }
 const p=apply(s);
 assert.equal(p.updates.length,15);
 assert.equal(get(s,"QUARTERFINAL0").home_team_code,"A1");
 assert.equal(get(s,"QUARTERFINAL0").away_team_code,"A2");
 assert.equal(get(s,"ROUND_OF_160").home_score,2);
});
test("resultado empatado no clasifica arbitrariamente; otra plaza avanza",()=>{
 const s=fixture(); apply(s); score(get(s,"ROUND_OF_160"),1,1);score(get(s,"ROUND_OF_161"),0,2);
 const p=apply(s); assert.match(p.notices.join(" "),/empatado/);
 assert.equal(get(s,"QUARTERFINAL0").home_team_code,"Ganador Octavos 1");
 assert.equal(get(s,"QUARTERFINAL0").away_team_code,"B1");
});
test("corrección de ganador modifica solo el cruce sin jugar",()=>{
 const s=fixture();apply(s);score(get(s,"ROUND_OF_160"),2,0);apply(s);
 score(get(s,"ROUND_OF_160"),0,2);apply(s);
 assert.equal(get(s,"QUARTERFINAL0").home_team_code,"B2");
 score(get(s,"ROUND_OF_161"),0,2);apply(s);score(get(s,"QUARTERFINAL0"),1,0);apply(s);
 score(get(s,"ROUND_OF_160"),2,0);
 assert.throws(()=>plan(s),/ya tiene resultado/);
 assert.equal(get(s,"QUARTERFINAL0").home_team_code,"B2");
});
test("calendario inesperado o cruce antiguo ambiguo: rechaza sin cambios",()=>{
 const s=fixture();get(s,"ROUND_OF_160").home_team_code="INEXISTENTE";
 assert.throws(()=>plan(s),/inequívocamente/);
 const t=fixture();t.matches.pop();assert.throws(()=>plan(t),/Calendario/);
});
test("protege NP o datos ESMS de un cruce no jugado",()=>{
 const s=fixture(); apply(s); score(get(s,"ROUND_OF_160"),2,0);apply(s);
 get(s,"QUARTERFINAL0").esms_source="previo.stt";
 score(get(s,"ROUND_OF_160"),0,2); assert.throws(()=>plan(s),/datos ESMS/);
});
test("empate con ganador oficial inscrito conserva el marcador y clasifica",()=>{
 const s=fixture(); apply(s); const m=get(s,"ROUND_OF_160"); score(m,2,2);
 m.leyendas_winner_team_code=m.away_team_code;
 apply(s); assert.equal(get(s,"QUARTERFINAL0").home_team_code,"B2");
 assert.equal(m.home_score,2); assert.equal(m.away_score,2);
});
