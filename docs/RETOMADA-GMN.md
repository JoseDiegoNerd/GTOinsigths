# Retomada — Google Meu Negócio (atualizado em 16/12/2026)

Guia para continuar o trabalho do módulo Google Meu Negócio em outro computador.

## Estado atual
- `main` no GitHub tem tudo (PRs #5 e #6 mesclados). A Vercel publica `public/` a partir do `main`.
- Edge Functions em produção (projeto Supabase `ysreenjwihmwzockyrls`):
  `gmn-agentes` e `google-gbp-sync` (ambas com `verify_jwt = false`, validam JWT/cron por dentro),
  `google-oauth-callback` (`verify_jwt = false`), `google-gbp-location-update`, `google-gbp-review-reply`,
  `google-gbp-media-upload`.
- Migrations aplicadas no banco: até `20261209_047_gmn_governanca_agentes.sql`.

## Pendências (em ordem)
1. **Aplicar a migration `supabase/migrations/20261214_048_gmn_reviews_filtros_agendamento.sql`.**
   O front já em produção usa a view `vw_gmn_avaliacoes` criada por ela: sem a migration, os filtros
   do bloco "Avaliações Recentes" mostram "Não foi possível filtrar". Ela também troca o cron
   `gmn-agentes-semanal` (hoje dispara os 12 agentes juntos e gera HTTP 429 no Gemini) por um que
   roda um agente por vez, e cria o cron `gmn-sync-diario` (uma conta Google por vez).
   ```
   npx supabase db query --linked -f supabase/migrations/20261214_048_gmn_reviews_filtros_agendamento.sql
   ```
2. **Ativar a "Google My Business API"** (`mybusiness.googleapis.com`) no projeto Google Cloud
   `923028171601`. Sem ela, avaliações, notas e fotos ficam vazias (o log da sync avisa).
3. **Cota do Gemini:** a chave `GEMINI_API_KEY` parece estar no plano gratuito e a cota diária acabou
   em 14/12. Ativar faturamento ou trocar o modelo pela variável `GEMINI_MODEL` (padrão `gemini-3.5-flash`).
4. Depois de 1–3: rodar a sincronização (botão "Sincronizar Todas") e os agentes da Free Center
   Calçados (Auditor, Estrategista, Analista), que ficaram sem rodada nova em 14/12.

## Configurar outro computador
1. `git clone https://github.com/JoseDiegoNerd/GTOinsigths.git` (ou restaurar o bundle do backup local).
2. Node.js instalado; `npm install` na raiz (traz a CLI do Supabase usada via `npx --no-install supabase`).
3. `npx supabase login` e `npx supabase link --project-ref ysreenjwihmwzockyrls`.
4. Deploy de funções: `npx supabase functions deploy <nome> --project-ref ysreenjwihmwzockyrls`
   (o `config.toml` já define `verify_jwt = false` onde precisa).

## Segredos (só os nomes; os valores ficam no Supabase, nunca no git)
- Edge Functions: `GEMINI_API_KEY`, `GEMINI_MODEL` (opcional), `GOOGLE_CLIENT_ID`, `GOOGLE_CLIENT_SECRET`,
  `GOOGLE_REDIRECT_URI`, `GMN_AGENTES_CRON_SECRET`, `APP_ALLOWED_ORIGINS`, `META_*`, `INSTAGRAM_SYNC_CRON_SECRET`.
- Vault do banco: `gmn_agentes_cron_secret` (mesmo valor de `GMN_AGENTES_CRON_SECRET`; usado pelos crons).

## Mapa do código
- `supabase/functions/_shared/gmn-agentes.ts` — os 4 agentes (números calculados no servidor; o Gemini só redige).
- `supabase/functions/_shared/ia.ts` — chamada ao Gemini (JSON estruturado, retry com `retryDelay`, prazo).
- `supabase/functions/gmn-agentes/index.ts` — roda 1 agente para 1 marca; `acao: "rascunho"` gera minuta de resposta.
- `supabase/functions/google-gbp-sync/index.ts` — sync em lotes de 5 lojas; modo cron por `x-cron-secret`.
- `public/index.html` — página Google Meu Negócio (busque por `gmn`).
- Migrations 046–048 — colunas de avaliação, governança (transferir/remover unidade), agentes, view e crons.
