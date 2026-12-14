-- GTO Insights - Google Meu Negocio: filtros de avaliacoes e agendamentos escalonados.
--
-- 1. vw_gmn_avaliacoes: avaliacoes do Google com o sentimento classificado pela IA (comments_reputation)
--    e a unidade, para o bloco "Avaliacoes Recentes" filtrar no servidor por marca, nota, status de
--    resposta, sentimento e texto. security_invoker: valem as policies de RLS das tabelas de origem.
--
-- 2. Agentes: a rodada de segunda disparava as 12 chamadas (4 agentes x 3 marcas) no mesmo segundo e
--    o Gemini devolvia 429 (limite por minuto) para quase todas (14/12/2026). Agora um job roda a cada
--    3 minutos entre 11:00 e 12:57 UTC de segunda e dispara UMA rodada pendente por vez, escolhida por
--    gto_gmn_proximo_agente_agendado(). Falhas sao tentadas de novo (ate 3 vezes no dia).
--
-- 3. Sincronizacao diaria do Google (avaliacoes, metricas, fotos): antes so manual. Um job a cada
--    15 minutos entre 09:00 e 10:45 UTC sincroniza UMA conta confirmada ainda nao sincronizada nas
--    ultimas 20 horas, a mais antiga primeiro. Termina antes da rodada dos agentes de segunda.
--
-- Os dois jobs usam o segredo gmn_agentes_cron_secret do Vault (ja criado na 047).
-- Seguro para rodar mais de uma vez.

begin;

-- ---------------------------------------------------------------------------------------------
-- 1. View de avaliacoes com sentimento
-- ---------------------------------------------------------------------------------------------
create or replace view public.vw_gmn_avaliacoes
with (security_invoker = true)
as
select
  a.id,
  a.review_id,
  a.local_id,
  a.marca,
  a.autor_nome,
  a.autor_foto_url,
  a.rating,
  a.comentario,
  a.avaliado_em,
  a.status_resposta,
  a.resposta_texto,
  a.resposta_em,
  l.nome_loja,
  l.oculta as local_oculta,
  cr.sentiment,
  cr.category_tag
from public.integracao_google_avaliacoes a
join public.integracao_google_locais l on l.id = a.local_id
left join public.comments_reputation cr
  on cr.marca = a.marca and cr.source = 'google_business' and cr.external_id = a.review_id;

comment on view public.vw_gmn_avaliacoes is
  'Avaliacoes do Google Meu Negocio com unidade e sentimento da IA. security_invoker: respeita o RLS por marca.';

grant select on public.vw_gmn_avaliacoes to authenticated;
revoke all on public.vw_gmn_avaliacoes from anon;

create index if not exists integracao_google_avaliacoes_local_data_idx
  on public.integracao_google_avaliacoes (local_id, avaliado_em desc);

-- ---------------------------------------------------------------------------------------------
-- 2. Agentes: uma rodada por vez
-- ---------------------------------------------------------------------------------------------
create or replace function public.gto_gmn_proximo_agente_agendado()
returns table (agente text, marca public.bandeira_marca)
language sql
stable
security definer
set search_path = public
as $$
  with pares as (
    select a.agente, m.marca, a.ordem
    from (select distinct c.marca
          from public.integracao_google_contas c
          where c.ativo and c.conta_confirmada and not c.ignorada) m
    cross join (values ('analista_performance', 1), ('auditor_perfis', 2), ('guardiao_reputacao', 3), ('estrategista_local', 4))
      as a(agente, ordem)
  ),
  hoje as (
    select e.agente, e.marca,
           bool_or(e.status = 'concluido') as concluido,
           bool_or(e.status = 'executando' and e.iniciado_em > now() - interval '10 minutes') as rodando,
           count(*) filter (where e.status = 'erro') as erros
    from public.gmn_agentes_execucoes e
    where e.origem = 'agendado' and e.iniciado_em >= date_trunc('day', now())
    group by e.agente, e.marca
  )
  select p.agente, p.marca
  from pares p
  left join hoje h on h.agente = p.agente and h.marca = p.marca
  -- Nada dispara enquanto outra rodada agendada estiver em andamento (uma por vez).
  where not exists (
    select 1 from public.gmn_agentes_execucoes x
    where x.origem = 'agendado' and x.status = 'executando' and x.iniciado_em > now() - interval '10 minutes'
  )
    and coalesce(h.concluido, false) = false
    and coalesce(h.rodando, false) = false
    and coalesce(h.erros, 0) < 3
  order by coalesce(h.erros, 0), p.ordem, p.marca
  limit 1;
$$;

revoke all on function public.gto_gmn_proximo_agente_agendado() from public, anon, authenticated;

do $$
begin
  if exists (select 1 from cron.job where jobname = 'gmn-agentes-semanal') then
    perform cron.unschedule('gmn-agentes-semanal');
  end if;
end $$;

select cron.schedule(
  'gmn-agentes-semanal',
  '*/3 11-12 * * 1',
  $cron$
  select net.http_post(
    url := 'https://ysreenjwihmwzockyrls.supabase.co/functions/v1/gmn-agentes',
    headers := jsonb_build_object(
      'Content-Type', 'application/json',
      'x-cron-secret', (select decrypted_secret from vault.decrypted_secrets where name = 'gmn_agentes_cron_secret')
    ),
    body := jsonb_build_object('agente', p.agente, 'marca', p.marca, 'origem', 'agendado'),
    timeout_milliseconds := 150000
  )
  from public.gto_gmn_proximo_agente_agendado() p;
  $cron$
);

-- ---------------------------------------------------------------------------------------------
-- 3. Sincronizacao diaria, uma conta por vez
-- ---------------------------------------------------------------------------------------------
create or replace function public.gto_gmn_proxima_conta_sync()
returns table (integracao_id uuid)
language sql
stable
security definer
set search_path = public
as $$
  select c.id
  from public.integracao_google_contas c
  where c.ativo and c.conta_confirmada and not c.ignorada
    and (c.ultima_sincronizacao_em is null or c.ultima_sincronizacao_em < now() - interval '20 hours')
    -- No maximo 2 tentativas por dia, para o job nao ficar preso numa conta com falha.
    and (
      select count(*) from public.logs_integracao_google lg
      where lg.integracao_id = c.id and lg.tipo_evento = 'sync_gbp' and lg.status = 'iniciado'
        and lg.criado_em > now() - interval '20 hours'
    ) < 2
  order by c.ultima_sincronizacao_em nulls first
  limit 1;
$$;

revoke all on function public.gto_gmn_proxima_conta_sync() from public, anon, authenticated;

do $$
begin
  if exists (select 1 from cron.job where jobname = 'gmn-sync-diario') then
    perform cron.unschedule('gmn-sync-diario');
  end if;
end $$;

select cron.schedule(
  'gmn-sync-diario',
  '*/15 9-10 * * *',
  $cron$
  select net.http_post(
    url := 'https://ysreenjwihmwzockyrls.supabase.co/functions/v1/google-gbp-sync',
    headers := jsonb_build_object(
      'Content-Type', 'application/json',
      'x-cron-secret', (select decrypted_secret from vault.decrypted_secrets where name = 'gmn_agentes_cron_secret')
    ),
    body := jsonb_build_object('integracao_id', p.integracao_id),
    timeout_milliseconds := 150000
  )
  from public.gto_gmn_proxima_conta_sync() p;
  $cron$
);

commit;
