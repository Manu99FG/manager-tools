import { rankStandings } from "./standings-ranking";
import type { Competition, CompetitionMatch, CompetitionTeam, StandingRow } from "./competition-types";

export function buildStandings(
  competition: Competition,
  teams: CompetitionTeam[],
  matches: CompetitionMatch[]
): StandingRow[] {
  const table = new Map<
    string,
    Omit<StandingRow, "position" | "goalDifference">
  >();

  for (const team of teams) {
    table.set(team.team_code, {
      teamCode: team.team_code,
      played: 0,
      won: 0,
      drawn: 0,
      lost: 0,
      goalsFor: 0,
      goalsAgainst: 0,
      noPresented: 0,
      points: 0,
    });
  }

  for (const match of matches) {
    if (
      match.status !== "PLAYED" ||
      match.home_score === null ||
      match.away_score === null
    ) {
      continue;
    }

    const home = table.get(match.home_team_code);
    const away = table.get(match.away_team_code);

    if (!home || !away) continue;

    home.played += 1;
    away.played += 1;

    if (match.home_no_show) {
      home.noPresented += 1;
    }

    if (match.away_no_show) {
      away.noPresented += 1;
    }

    home.goalsFor += match.home_score;
    home.goalsAgainst += match.away_score;

    away.goalsFor += match.away_score;
    away.goalsAgainst += match.home_score;

    if (match.home_no_show && match.away_no_show) { home.lost += 1; away.lost += 1; continue; }
    if (match.home_score > match.away_score) {
      home.won += 1;
      away.lost += 1;

      home.points += competition.points_win;
      away.points += competition.points_loss;
    } else if (match.home_score < match.away_score) {
      away.won += 1;
      home.lost += 1;

      away.points += competition.points_win;
      home.points += competition.points_loss;
    } else {
      home.drawn += 1;
      away.drawn += 1;

      home.points += competition.points_draw;
      away.points += competition.points_draw;
    }
  }

  const rows = Array.from(table.values()).map((row) => ({
    ...row,
    position: 0,
    goalDifference: row.goalsFor - row.goalsAgainst,
  }));

  return rankStandings(
    rows,
    matches.map((match) => ({
      homeTeamCode: match.home_team_code,
      awayTeamCode: match.away_team_code,
      homeScore: match.home_score,
      awayScore: match.away_score,
      status: match.status,
      homeNoShow: Boolean(match.home_no_show), awayNoShow: Boolean(match.away_no_show),
    })),
    {
      win: competition.points_win,
      draw: competition.points_draw,
      loss: competition.points_loss,
    }
  ).map((row, index) => ({ ...row, position: index + 1 }));
}
