import type { Competition, CompetitionMatch, CompetitionRound, CompetitionTeam, StandingRow } from "./competition-types";

export type LeyendasMatch = CompetitionMatch & {
  leyendas_home_slot: string | null;
  leyendas_away_slot: string | null;
};
export type LeyendasSnapshot = {
  competition: Competition;
  teams: CompetitionTeam[];
  rounds: CompetitionRound[];
  matches: LeyendasMatch[];
};
export type SlotUpdate = {
  id: string;
  home_team_code: string;
  away_team_code: string;
  leyendas_home_slot: string;
  leyendas_away_slot: string;
};

const classes = "ABCDEFGH".split("").map(c => "Clase " + c);
export const LEYENDAS_BRACKET = [
  { stage: "ROUND_OF_16", label: "Octavos", slots: [
    ["1º Clase A","2º Clase B"], ["2º Clase A","1º Clase B"],
    ["1º Clase C","2º Clase D"], ["2º Clase C","1º Clase D"],
    ["1º Clase E","2º Clase F"], ["2º Clase E","1º Clase F"],
    ["1º Clase G","2º Clase H"], ["2º Clase G","1º Clase H"],
  ] },
  { stage: "QUARTERFINAL", label: "Cuartos", slots: Array.from({length: 4}, (_, i) => ["Ganador Octavos " + (i*2+1), "Ganador Octavos " + (i*2+2)]) },
  { stage: "SEMIFINAL", label: "Semifinal", slots: Array.from({length: 2}, (_, i) => ["Ganador Cuartos " + (i*2+1), "Ganador Cuartos " + (i*2+2)]) },
  { stage: "FINAL", label: "Final", slots: [["Ganador Semifinal 1", "Ganador Semifinal 2"]] },
];

const played = (m: LeyendasMatch) => m.status === "PLAYED" && m.home_score !== null && m.away_score !== null;
const safeToReplace = (m: LeyendasMatch) =>
  ["SCHEDULED", "POSTPONED"].includes(m.status) && m.home_score === null &&
  m.away_score === null && m.played_at === null && m.esms_source === null &&
  !m.home_no_show && !m.away_no_show && !m.leyendas_winner_team_code && m.stt_home_score === null && m.stt_away_score === null;

export function planLeyendas(
  snapshot: LeyendasSnapshot,
  rank: (competition: Competition, teams: CompetitionTeam[], matches: CompetitionMatch[]) => StandingRow[],
) {
  const { competition, teams, rounds, matches } = snapshot;
  const updates: SlotUpdate[] = [];
  const notices: string[] = [];
  const values = new Map<string, string>();
  let champion: string | null = null;
  const teamsByCode = new Map(teams.map(t => [t.team_code, t]));
  if (teams.length !== 32 || teamsByCode.size !== 32 ||
      classes.some(c => teams.filter(t => t.group_name === c).length !== 4)) {
    throw new Error("Copa de Leyendas: se necesitan ocho clases de cuatro equipos.");
  }
  const groupRounds = new Set(rounds.filter(r => r.stage === "GROUP").map(r => r.id));
  const groupMatches = matches.filter(m => m.round_id && groupRounds.has(m.round_id));
  if (groupRounds.size !== 6 || groupMatches.length !== 96 ||
      groupMatches.some(m => !teamsByCode.has(m.home_team_code) ||
        teamsByCode.get(m.home_team_code)?.group_name !== teamsByCode.get(m.away_team_code)?.group_name)) {
    throw new Error("Calendario de clases inesperado: se esperaban seis jornadas y 96 partidos. No se modificó ningún cruce.");
  }

  for (const c of classes) {
    const group = teams.filter(t => t.group_name === c);
    const codes = new Set(group.map(t => t.team_code));
    const fixtures = groupMatches.filter(m => codes.has(m.home_team_code));
    if (fixtures.length !== 12 || group.some(h => group.some(a => h !== a &&
      fixtures.filter(m => m.home_team_code === h.team_code && m.away_team_code === a.team_code).length !== 1))) {
      throw new Error("Calendario incompleto o duplicado en " + c + ".");
    }
  }

  // No se clasifican equipos provisionalmente mientras haya partidos de clases pendientes.
  const groupsComplete = groupMatches.every(played);
  if (groupsComplete) {
    for (const c of classes) {
      const group = teams.filter(t => t.group_name === c);
      const standings = rank(competition, group, groupMatches.filter(m => group.some(t => t.team_code === m.home_team_code)));
      if (standings.length !== 4) throw new Error("Clasificación incompleta en " + c);
      values.set("1º " + c, standings[0].teamCode);
      values.set("2º " + c, standings[1].teamCode);
    }
  } else {
    notices.push("Fase de clases pendiente: " + groupMatches.filter(played).length + "/96 partidos jugados.");
  }

  for (const phase of LEYENDAS_BRACKET) {
    const phaseRounds = rounds.filter(r => r.stage === phase.stage);
    const fixtures = matches.filter(m => phaseRounds.some(r => r.id === m.round_id));
    if (phaseRounds.length !== 1 || fixtures.length !== phase.slots.length) {
      throw new Error("Formato de " + phase.label + " inesperado; no se regenerará el calendario.");
    }
    const used = new Set<string>();
    for (const [index, [homeSlot, awaySlot]] of phase.slots.entries()) {
      const home = values.get(homeSlot) ?? homeSlot;
      const away = values.get(awaySlot) ?? awaySlot;
      // Una plaza ya registrada es estable. Para datos antiguos solo se admite
      // una correspondencia inequívoca con sus etiquetas o clasificados actuales.
      const candidates = fixtures.filter(m => !used.has(m.id) &&
        (m.leyendas_home_slot || m.leyendas_away_slot
          ? m.leyendas_home_slot === homeSlot && m.leyendas_away_slot === awaySlot
          : [homeSlot, home].includes(m.home_team_code) && [awaySlot, away].includes(m.away_team_code)));
      if (candidates.length !== 1) {
        throw new Error(phase.label + " " + (index + 1) + ": no se pudo identificar inequívocamente el cruce original. No se modificó ningún partido.");
      }
      const m = candidates[0];
      used.add(m.id);
      const changesTeams = m.home_team_code !== home || m.away_team_code !== away;
      if (changesTeams && !safeToReplace(m)) {
        throw new Error(phase.label + " " + (index + 1) + ": el cruce ya tiene resultado, NP o datos ESMS. No se puede cambiar sus equipos.");
      }
      if (changesTeams || m.leyendas_home_slot !== homeSlot || m.leyendas_away_slot !== awaySlot) {
        updates.push({id: m.id, home_team_code: home, away_team_code: away, leyendas_home_slot: homeSlot, leyendas_away_slot: awaySlot});
      }
      if (played(m)) {
        if (!values.has(homeSlot) || !values.has(awaySlot)) {
          throw new Error(phase.label + " " + (index + 1) + ": hay un resultado con plazas todavía sin resolver.");
        }
        const winner = m.home_score === m.away_score
          ? ([home, away].includes(m.leyendas_winner_team_code ?? "") ? m.leyendas_winner_team_code : null)
          : m.home_score! > m.away_score! ? home : away;
        if (!winner) {
          notices.push(phase.label + " " + (index + 1) + (m.home_no_show && m.away_no_show ? " doble NP: pendiente de decisión administrativa." : " empatado: falta un vencedor oficial."));
        } else {
          if (phase.stage === "FINAL") champion = winner;
          else values.set("Ganador " + phase.label + " " + (index + 1), winner);
        }
      }
    }
  }
  return {updates, notices, champion};
}
