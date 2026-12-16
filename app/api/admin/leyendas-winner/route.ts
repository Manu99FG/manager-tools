import { NextResponse } from "next/server";
import { isAdminSession } from "@/lib/admin-auth";
import { getSupabaseAdmin } from "@/lib/supabase-admin";
import { isLeyendasName, syncLeyendasAfterMatch } from "@/lib/leyendas-sync";

export async function POST(request: Request) {
  if (!(await isAdminSession())) return NextResponse.json({error: "No autorizado."}, {status: 401});
  try {
    const {matchId, winnerTeamCode} = await request.json();
    if (typeof matchId !== "string" || typeof winnerTeamCode !== "string") {
      return NextResponse.json({error: "Datos no válidos."}, {status: 400});
    }
    const supabase = getSupabaseAdmin();
    const {data: m, error} = await supabase.from("matches")
      .select("id,competition_id,round_id,home_team_code,away_team_code,home_score,away_score,status")
      .eq("id", matchId).single();
    if (error) throw error;
    const {data: c, error: ce} = await supabase.from("competitions").select("name").eq("id",m.competition_id).single();
    if (ce) throw ce;
    const {data: r, error: re} = await supabase.from("competition_rounds").select("stage").eq("id",m.round_id).single();
    if (re) throw re;
    if (!isLeyendasName(c.name) || !["ROUND_OF_16","QUARTERFINAL","SEMIFINAL","FINAL"].includes(r.stage) ||
        m.status !== "PLAYED" || m.home_score === null || m.home_score !== m.away_score ||
        ![m.home_team_code,m.away_team_code].includes(winnerTeamCode)) {
      return NextResponse.json({error:"El partido no es un empate resuelto de Copa de Leyendas."},{status:409});
    }
    const {data: saved,error: se} = await supabase.from("matches").update({leyendas_winner_team_code:winnerTeamCode})
      .eq("id", matchId).eq("status","PLAYED").eq("home_score",m.home_score).eq("away_score",m.away_score)
      .eq("home_team_code",m.home_team_code).eq("away_team_code",m.away_team_code).select("id").maybeSingle();
    if (se) throw se;
    if (!saved) throw new Error("El resultado ha cambiado. Recarga la página.");
    return NextResponse.json({ok:true,...(await syncLeyendasAfterMatch(matchId))});
  } catch (error) {
    return NextResponse.json({error:error && typeof error === "object" && "message" in error ? String(error.message) : String(error)}, {status:409});
  }
}
