import { test } from "node:test";
import assert from "node:assert/strict";
import { validateOriginalTeamsheet } from "../lib/original-sht-checker.ts";

const positions = ["GK","DF","DF","DF","DF","DM","MF","MF","AM","FW","FW","GK","DF","MF","AM","FW"];
const roster = positions.map((_, i) => ({name: "Player_"+(i+1), st: 10, tk: 10, ps: 10, sh: 10}));
const sheet = ["CEL","N","",...positions.map((p,i)=>p+" "+roster[i].name),"","PK: Player_10","","AGG 15"].join("\n");
const league = {Positions:1,Tactic_7:1,Max_Skill:30,Min_DF:2,Max_DF:8,Min_MF:2,Max_MF:8,Max_DM:8,Max_AM:8,Max_FW:5};
const check = (condition, config = league) => validateOriginalTeamsheet({teamsheetText: sheet+"\nSUB 6 12 GK IF "+condition,roster,league:config});
for (const kind of ["RED","YELLOW","INJURED"]) {
  test(kind+" admite 1–16 y conserva el número", () => {
    for(let i=1;i<=16;i++) {
      const result=check(kind+" "+i);
      assert.equal(result.valid,true,JSON.stringify(result));
      assert.deepEqual(result.teamsheet.orders[1].predicates,[{kind,position:String(i)}]);
    }
  });
  test(kind+" conserva posiciones propias y del rival", () => {
    for (const pos of ["GK","DF","DM","MF","AM","FW","OGK","ODF","ODM","OMF","OAM","OFW","OPL"]) {
      assert.equal(check(kind+" "+pos).valid,true);
    }
  });
  test(kind+" rechaza números y posiciones inválidos", () => {
    for (const bad of ["0","17","99","-1","1.5","2x","XYZ",""]) {
      const result=check(kind+" "+bad);
      assert.equal(result.valid,false,bad);
      assert.equal(result.error.code,"CONDITIONAL");
    }
  });
  test(kind+" respeta configuración de posiciones", () => {
    const basic={...league,Positions:0};
    // La plantilla básica tampoco puede contener DM/AM; adaptar solo para esta prueba.
    const basicSheet=sheet.replace(/^DM /gm,"MF ").replace(/^AM /gm,"MF ");
    const validate = (ref)=>validateOriginalTeamsheet({teamsheetText:basicSheet+"\nSUB 6 12 GK IF "+kind+" "+ref,roster,league:basic});
    assert.equal(validate("DM").valid,false);
    assert.equal(validate("1").valid,true);
    assert.equal(validate("DF").valid,true);
  });
}
test("Referencia numérica combinada con minuto y marcador", () => {
  const result=check("INJURED 2 MIN >= 63 SCORE <= 0");
  assert.equal(result.valid,true);
  assert.deepEqual(result.teamsheet.orders[1].predicates,[
    {kind:"INJURED",position:"2"},
    {kind:"MIN",operator:">=",value:63,rawValue:"63"},
    {kind:"SCORE",operator:"<=",value:0,rawValue:"0"}
  ]);
});
