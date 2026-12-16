import { getSupabaseAdmin } from "@/lib/supabase-admin";

export const isEuropeanCup = (name: string) => ["champions league","conference league","copa intertoto","intertoto"].includes(name.trim().toLocaleLowerCase("es"));
export type EuropeanDecision = {stage:string; tie:number; home:string; away:string; homeGoals:number; awayGoals:number; winner:string|null; signature:string};
export type EuropeanState = {updated:number; champion:string|null; runner_up?:string|null; notice:string; has_error:boolean; decisions:EuropeanDecision[]};
export async function getEuropeanState(id:string):Promise<EuropeanState|null> {
 const {data,error}=await getSupabaseAdmin().from("european_r27_state").select("updated,champion,runner_up,notice,has_error,decisions").eq("competition_id",id).maybeSingle();
 if(error) throw error;
 return data as EuropeanState|null;
}

// Used by historical views; no changes to historical editions without R27 state.
export async function getEuropeanPodiums(cups:{id:string;name:string}[]) {
 const ids=cups.filter(c=>isEuropeanCup(c.name)).map(c=>c.id);
 const map=new Map<string,{champion:string|null;runner_up:string|null;has_error:boolean}>();
 if (!ids.length) return map;
 const {data,error}=await getSupabaseAdmin().from("european_r27_state").select("competition_id,champion,runner_up,has_error").in("competition_id",ids);
 if(error){console.error("Consulta de palmarés europeo:",error);return map;}
 for(const r of data??[]) if(!r.has_error) map.set(r.competition_id,r);
 return map;
}
