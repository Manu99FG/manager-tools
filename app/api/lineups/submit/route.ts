import { NextResponse } from "next/server";

// El envío oficial desde la web ya no está disponible.
export async function POST() {
  return NextResponse.json(
    { error: "El envío de alineaciones desde la web está deshabilitado." },
    { status: 410 },
  );
}
