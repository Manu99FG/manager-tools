import {test} from "node:test";
import assert from "node:assert/strict";
import {applyLeyendasDisplayOrder,leyendasDisplayLabel,LEYENDAS_OCTAVOS_DISPLAY_PAIRS} from "../lib/leyendas-display-order.ts";
const rounds=[{id:"oct",stage:"ROUND_OF_16",name:"Octavos de final"},{id:"q",stage:"QUARTERFINAL",name:"Cuartos de final"}];
const matches=LEYENDAS_OCTAVOS_DISPLAY_PAIRS.map(([home,away],i)=>({
 id:"match-"+i,round_id:"oct",home_team_code:home,away_team_code:away,
 home_score:i+1,away_score:i,scheduled_at:"2026-12-01",status:"PLAYED",
 stats:[{player_id:"keep",goals:i+1}],leyendas_home_slot:null,leyendas_away_slot:null,
}));
const other={id:"quarter",round_id:"q",home_team_code:"FCB",away_team_code:"CHE",home_score:null,away_score:null,status:"SCHEDULED"};
test("ordena los ocho encuentros sin cambiar su identidad, resultados, fechas o estadísticas",()=>{
 const input=[...matches].reverse();input.splice(3,0,other);
 const original=structuredClone(input);
 const output=applyLeyendasDisplayOrder("Copa de Leyendas",rounds,input);
 const displayed=output.filter(m=>m.round_id==="oct");
 assert.deepEqual(displayed.map(m=>m.id),matches.map(m=>m.id));
 assert.deepEqual(displayed.map(m=>m.leyendas_display_number),[1,2,3,4,5,6,7,8]);
 assert.deepEqual(displayed.map(({leyendas_display_number,leyendas_official_number,...m})=>m),matches);
 assert.equal(output[3],other);
 assert.deepEqual(input,original);
});
test("no altera local/visitante ni marcador si el partido existente tiene orientación inversa",()=>{
 const flipped=[...matches];
 flipped[0]={...flipped[0],home_team_code:"MUN",away_team_code:"FCB",home_score:4,away_score:2};
 const result=applyLeyendasDisplayOrder("Copa de Leyendas",rounds,flipped.reverse());
 assert.equal(result[0].home_team_code,"MUN");
 assert.equal(result[0].home_score,4);
 assert.equal(result[0].leyendas_display_number,1);
});
test("conserva plaza original cuando difiere de número visual",()=>{
 const input=matches.map((m,i)=>i===0?{...m,leyendas_home_slot:"1º Clase C",leyendas_away_slot:"2º Clase D"}:m);
 const out=applyLeyendasDisplayOrder("Copa de Leyendas",rounds,input);
 assert.equal(out[0].leyendas_display_number,1);
 assert.equal(out[0].leyendas_official_number,3);
 assert.equal(out[0].leyendas_home_slot,"1º Clase C");
 assert.equal(leyendasDisplayLabel(1,3),"Octavos de final 1 · plaza original 3");
});
test("otras competiciones y otras ediciones no se reordenan",()=>{
 const input=[...matches].reverse();
 assert.equal(applyLeyendasDisplayOrder("Champions League",rounds,input),input);
 const otherEdition=input.map((m,i)=>i===0?{...m,away_team_code:"RMA"}:m);
 assert.equal(applyLeyendasDisplayOrder("Copa de Leyendas",rounds,otherEdition),otherEdition);
 assert.equal(applyLeyendasDisplayOrder("Copa de Leyendas",rounds,input.slice(1)).length,7);
});
test("duplicados y cruces no identificados no reciben numeración inventada",()=>{
 const ambiguous=[...matches.slice(0,7),{...matches[0],id:"duplicate"}];
 assert.equal(applyLeyendasDisplayOrder("Copa de Leyendas",rounds,ambiguous),ambiguous);
 assert.equal(leyendasDisplayLabel(undefined,null),null);
});
