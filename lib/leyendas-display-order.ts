/**
 * Orden de presentación solicitado para estos ocho cruces concretos.
 * No modifica ni reasigna plazas del cuadro, no cambia local/visitante,
 * no escribe en Supabase y no se aplica a otras combinaciones de equipos.
 */
export const LEYENDAS_OCTAVOS_DISPLAY_PAIRS = [
  ["FCB","MUN"], ["CHE","BDO"], ["JUV","BMU"], ["LIV","NAP"],
  ["AJA","PSV"], ["ROM","MAR"], ["ATM","SLB"], ["FLA","IND"],
] as const;

type Fixture = {
  id: string;
  round_id: string | null;
  home_team_code: string;
  away_team_code: string;
  leyendas_home_slot?: string | null;
  leyendas_away_slot?: string | null;
};
type Round = {id:string;stage:string|null;name:string};

const slots = [
  ["1º Clase A","2º Clase B"], ["2º Clase A","1º Clase B"],
  ["1º Clase C","2º Clase D"], ["2º Clase C","1º Clase D"],
  ["1º Clase E","2º Clase F"], ["2º Clase E","1º Clase F"],
  ["1º Clase G","2º Clase H"], ["2º Clase G","1º Clase H"],
];
function pairKey(home:string,away:string) {
  return [home.trim().toUpperCase(),away.trim().toUpperCase()].sort().join("|");
}
function norm(s?:string|null) { return s?.trim().toLowerCase() ?? ""; }
function officialNumber(m:Fixture):number|null {
  const h=norm(m.leyendas_home_slot),a=norm(m.leyendas_away_slot);
  const index=slots.findIndex(([hs,as])=>norm(hs)===h&&norm(as)===a);
  return index < 0 ? null : index+1;
}

export type LeyendasDisplayMetadata = {
  leyendas_display_number?:number;
  leyendas_official_number?:number|null;
};
export function applyLeyendasDisplayOrder<T extends Fixture>(
  competitionName:string, rounds:Round[], matches:T[]
): (T & LeyendasDisplayMetadata)[] {
  if(norm(competitionName)!=="copa de leyendas") return matches;
  const octavos=rounds.filter(r=>r.stage==="ROUND_OF_16" ||
    (!r.stage&&norm(r.name)==="octavos de final"));
  if(octavos.length!==1) return matches;
  const roundId=octavos[0].id;
  const current=matches.filter(m=>m.round_id===roundId);
  if(current.length!==LEYENDAS_OCTAVOS_DISPLAY_PAIRS.length) return matches;
  const ordered:(T & LeyendasDisplayMetadata)[]=[];
  const used=new Set<string>();
  for(const [index,[home,away]] of LEYENDAS_OCTAVOS_DISPLAY_PAIRS.entries()){
    const candidates=current.filter(m=>pairKey(m.home_team_code,m.away_team_code)===pairKey(home,away));
    if(candidates.length!==1||used.has(candidates[0].id)) return matches;
    const m=candidates[0];
    used.add(m.id);
    ordered.push({...m,leyendas_display_number:index+1,leyendas_official_number:officialNumber(m)});
  }
  let index=0;
  // Solo reemplaza las posiciones de estos mismos encuentros dentro de la lista.
  // El objeto de cada partido conserva identidad, marcador, fecha y participantes.
  return matches.map(m=>m.round_id===roundId?ordered[index++]:m);
}

export function leyendasDisplayLabel(display?:number|null,official?:number|null):string|null {
  if(!display) return null;
  const suffix=official!=null&&official!==display ? ` · plaza original ${official}` : "";
  return `Octavos de final ${display}${suffix}`;
}
