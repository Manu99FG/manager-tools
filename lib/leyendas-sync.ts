import { getEuropeanState, isEuropeanCup } from "@/lib/european-sync";
import { getSupabaseAdmin } from "@/lib/supabase-admin";

export const isLeyendasName = (name: string) => name.trim().toLocaleLowerCase("es") === "copa de leyendas";

export type LeyendasSyncState = {
  updated: number;
  champion: string | null;
  notice: string;
  has_error: boolean;
  checked_at?: string;
};

function description(error: unknown) {
  if (error && typeof error === "object" && "message" in error) return String(error.message);
  return String(error);
}

// Herramienta de recuperación: utiliza exactamente el mismo motor SQL del trigger.
export async function syncLeyendas(competitionId: string): Promise<LeyendasSyncState> {
  const {data,error} = await getSupabaseAdmin().rpc("leyendas_r21_sync",{p_competition_id:competitionId});
  if (error) throw error;
  if (!data) throw new Error("Supabase no devolvió el estado de clasificación.");
  return data as LeyendasSyncState;
}

// Solo consulta: no vuelve a calcular ni a mutar los cruces al guardar desde la web.
export async function getLeyendasState(competitionId: string): Promise<LeyendasSyncState | null> {
  const {data,error} = await getSupabaseAdmin().from("leyendas_r21_state")
    .select("updated,champion,notice,has_error,checked_at").eq("competition_id",competitionId).maybeSingle();
  if (error) throw error;
  return data as LeyendasSyncState | null;
}

export async function syncLeyendasAfterMatch(matchId: string): Promise<{leyendasNotice?: string}> {
  try {
    const supabase = getSupabaseAdmin();
    const {data,error} = await supabase.from("matches").select("competition_id").eq("id",matchId).single();
    if (error) throw error;
    const {data:competition,error:compError} = await supabase.from("competitions").select("name").eq("id",data.competition_id).single();
    if (compError) throw compError;
    if (isEuropeanCup(competition.name)) {
      const state = await getEuropeanState(data.competition_id);
      if (!state) return {leyendasNotice:"Resultado guardado. No se encontró el estado europeo; comprueba la migración R27."};
      return {leyendasNotice:(state.has_error ? "Resultado guardado; incidencia de clasificación. " : "Clasificación automática de " + competition.name + ". ") + state.updated + " partidos actualizados. " + state.notice};
    }
    if (!isLeyendasName(competition.name)) return {};
    const state = await getLeyendasState(data.competition_id);
    if (!state) return {leyendasNotice:"Resultado guardado. No se encontró el estado del trigger R21; comprueba la migración SQL."};
    return {leyendasNotice: (state.has_error ? "Resultado guardado; incidencia de clasificación. " : "Clasificación automática de Copa de Leyendas. ") +
      state.updated + " cruces actualizados. " + state.notice};
  } catch (error) {
    console.error("Consulta de la clasificación automática:",error);
    return {leyendasNotice:"Resultado guardado. No se pudo consultar la clasificación automática: " + description(error)};
  }
}
