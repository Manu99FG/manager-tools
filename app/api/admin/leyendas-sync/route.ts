import { NextResponse } from "next/server";
import { isAdminSession } from "@/lib/admin-auth";
import { syncLeyendas } from "@/lib/leyendas-sync";

export async function POST(request: Request) {
  if (!(await isAdminSession())) return NextResponse.json({error: "No autorizado."}, {status: 401});
  try {
    const {competitionId} = await request.json();
    if (typeof competitionId !== "string" || !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(competitionId)) {
      return NextResponse.json({error: "Competición no válida."}, {status: 400});
    }
    return NextResponse.json({ok: true, ...(await syncLeyendas(competitionId))});
  } catch (error) {
    const message = error && typeof error === "object" && "message" in error ? String(error.message) : String(error);
    return NextResponse.json({error: message}, {status: 409});
  }
}
