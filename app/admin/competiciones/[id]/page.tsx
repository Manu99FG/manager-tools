import { getLeyendasState, isLeyendasName, type LeyendasSyncState } from "@/lib/leyendas-sync";
import {
  notFound,
  redirect,
} from "next/navigation";

import CompetitionMatchAdmin
  from "@/components/CompetitionMatchAdmin";

import {
  isAdminSession,
} from "@/lib/admin-auth";

import {
  getCompetitionPageData,
} from "@/lib/competitions";

export const dynamic =
  "force-dynamic";

export const revalidate =
  0;

type PageProps = {
  params: Promise<{
    id: string;
  }>;
};

export default async function AdminCompetitionPage({
  params,
}: PageProps) {
  const isAdmin =
    await isAdminSession();

  if (!isAdmin) {
    redirect("/admin");
  }

  const {
    id,
  } = await params;

  const data =
    await getCompetitionPageData(
      id
    );

  if (!data) {
    notFound();
  }

  let leyendasState: LeyendasSyncState | null = null;
  let leyendasStateError: string | undefined;
  if (isLeyendasName(data.competition.name)) {
    try { leyendasState = await getLeyendasState(id); }
    catch (e) {
      leyendasStateError = "No se pudo consultar la clasificación R21. Comprueba que se ha instalado la nueva migración SQL.";
      console.error(e);
    }
  }

  return (
    <CompetitionMatchAdmin
      leyendasState={leyendasState}
      leyendasStateError={leyendasStateError}
      data={
        data
      }
    />
  );
}
