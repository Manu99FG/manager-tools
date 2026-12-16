import { NextResponse } from "next/server";
import { isAdminSession } from "@/lib/admin-auth";
import { getSupabaseAdmin } from "@/lib/supabase-admin";
import { isEuropeanCup } from "@/lib/european-sync";

export async function POST(request:Request) {
 if(!(await isAdminSession())) return NextResponse.json({error:"No autorizado."},{status:401});
 try {
  const b=await request.json();
  if(typeof b.competitionId!=="string") return NextResponse.json({error:"Competición no válida."},{status:400});
  const db=getSupabaseAdmin();
  const {data:cup,error}=await db.from("competitions").select("name").eq("id",b.competitionId).single();
  if(error) throw error;
  if(!isEuropeanCup(cup.name)) return NextResponse.json({error:"No es una copa europea."},{status:400});
  const deciding=b.winnerTeamCode!==undefined;
  if(deciding && (typeof b.winnerTeamCode!=="string"||typeof b.signature!=="string"||!["QUARTERFINAL","SEMIFINAL","FINAL"].includes(b.stage)||!Number.isInteger(b.tie))) return NextResponse.json({error:"Desempate no válido."},{status:400});
  const result=deciding?await db.rpc("european_r27_choose",{p_competition_id:b.competitionId,p_stage:b.stage,p_tie:b.tie,p_signature:b.signature,p_team:b.winnerTeamCode}):await db.rpc("european_r27_sync",{p_competition_id:b.competitionId});
  if(result.error) throw result.error;
  return NextResponse.json({ok:true,...result.data});
 }catch(e){return NextResponse.json({error:e&&typeof e==="object"&&"message" in e?String(e.message):String(e)},{status:409});}
}
