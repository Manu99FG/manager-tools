Prueba de integración R21 con PostgreSQL (PGlite).

1. npm ci
2. npm install --no-save --package-lock=false @electric-sql/pglite@0.6.3
3. node --test tests/leyendas-r21-postgres.test.mjs tests/leyendas-r20.test.mjs

Node 24 o superior. Las pruebas crean una base de datos en memoria; no consumen
variables de entorno Supabase ni acceden a Vercel o a producción.
Alternativamente, usar PGLITE_MODULE con la ruta importable de una instalación
independiente de PGlite. La prueba ejecuta la migración SQL de forma real.
